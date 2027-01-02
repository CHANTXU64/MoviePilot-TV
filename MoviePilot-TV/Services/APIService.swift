import Combine
import Foundation
import Kingfisher

/// 统一错误文本选择器：逐项 trim 后按顺序取首个非空文本；全部无效返回 nil。
nonisolated func trimmedNonEmpty(_ candidates: [String?]) -> String? {
  for candidate in candidates {
    if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    {
      return trimmed
    }
  }
  return nil
}

nonisolated struct ApiResponse<T: Decodable>: Decodable {
  let success: Bool?
  let data: T?
  let message: String?
  let message_i18n: String?

  var localizedMessage: String? {
    trimmedNonEmpty([message_i18n, message])
  }
}

nonisolated struct SubscriptionLookupResult: Equatable, Sendable {
  let id: Int
  let mediaId: String
  let isResolvedMediaId: Bool
  let exactTarget: SubscriptionWriteTarget?
}

/// 登录请求成功后需要一次性交给 `SessionManager` 的结果：凭据、地址和候选传输里拿到的 Cookie。
struct APIServiceLoginResult {
  let token: Token
  let baseURL: String
  let cookies: [HTTPCookie]
  let check: AccountCheck
}

struct AccountCheck {
  var owner: OwnerEvidence
  var settings: GlobalSettings?
  var publishesSettings = true
  var versionFailure: VerificationFailure?
  var authenticationFailure: Error?
  var authenticated: Bool { authenticationFailure == nil }
  var retryAfter: Date?
}

/// 反向代理的 Cookie 始终按目标地址匹配。只有主动续发的探测才要求成功回包后再接收新令牌。
private enum ResourceCookiePolicy {
  case include
  case omit
  case renew

  var excludesResource: Bool { self != .include }
}

private struct APIServiceSessionLease {
  let credentialID: UUID
  let baseURL: String
  let token: String?
  let runtime: APIServiceSessionRuntime
  var resourceCookie: ResourceCookiePolicy = .include
}

private final class APIServiceSessionRuntime: @unchecked Sendable {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let transport: URLSession
  let discTransport: URLSession
  let cookieVault: ResourceCookieVault
  let imageDownloader: ProtectedImageDownloader
  let imageRedirectCoordinator: ProtectedImageRedirectCoordinator

  init(
    identifier: String = UUID().uuidString,
    baseURL: String,
    configuration baseConfiguration: URLSessionConfiguration,
    reusing previous: APIServiceSessionRuntime? = nil
  ) {
    let vault = ResourceCookieVault()
    cookieVault = vault
    imageRedirectCoordinator = previous?.imageRedirectCoordinator
      ?? ProtectedImageRedirectCoordinator(baseURL: baseURL, cookieHeader: { _ in nil })
    // 传输不保存 Cookie。每次换票只换凭据库，旧请求和图片跳转仍持有自己发出时的库。
    if let previous {
      transport = previous.transport
      discTransport = previous.discTransport
      imageDownloader = previous.imageDownloader
      return
    }
    let configuration = baseConfiguration.copy() as! URLSessionConfiguration
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    transport = URLSession(configuration: configuration)
    let streaming = URLSessionConfiguration.ephemeral
    streaming.httpCookieStorage = nil
    streaming.urlCredentialStorage = nil
    streaming.urlCache = nil
    streaming.httpShouldSetCookies = false
    #if TESTING
    streaming.protocolClasses = configuration.protocolClasses
    #endif
    discTransport = URLSession(configuration: streaming)

    imageDownloader = ProtectedImageDownloader(name: "moviepilot-session-\(identifier)")
    let imageConfiguration = baseConfiguration.copy() as! URLSessionConfiguration
    imageConfiguration.httpShouldSetCookies = false
    imageConfiguration.httpCookieStorage = nil
    imageDownloader.sessionConfiguration = imageConfiguration
  }

  func cancel() {
    cookieVault.revoke()
    transport.invalidateAndCancel()
    discTransport.invalidateAndCancel()
    imageDownloader.cancelAll()
  }
}

private struct CurrentUserResponse: Decodable {
  let id: Int
  let name: String
  let is_superuser: FlexibleBool?
  let avatar: String?
  let permissions: PermissionFlags?

  func token(accessToken: String) -> Token {
    Token(
      access_token: accessToken,
      token_type: "bearer",
      super_user: is_superuser,
      permissions: permissions?.categories ?? [:],
      features: permissions?.features ?? [:],
      user_id: id,
      user_name: name,
      avatar: avatar
    )
  }
}

nonisolated private func decodingContext(from error: DecodingError) -> DecodingError.Context? {
  switch error {
  case .typeMismatch(_, let context), .valueNotFound(_, let context),
    .keyNotFound(_, let context), .dataCorrupted(let context):
    return context
  @unknown default:
    return nil
  }
}

nonisolated private func firstNonWhitespaceByte(in data: Data) -> UInt8? {
  data.first { byte in
    byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D
  }
}

/// 不透明 ID 按单个路径段编码一次（MoviePilot 媒体 ID、Emby 条目 ID 共用）。
nonisolated func encodeMediaIDPathSegment(_ value: String) -> String? {
  let allowed = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:")
  return value.addingPercentEncoding(withAllowedCharacters: allowed)
}

nonisolated func redactedEndpointForLogging(_ endpoint: String) -> String {
  String(endpoint.split(separator: "?", maxSplits: 1).first ?? "")
    .split(separator: "#", maxSplits: 1)
    .first
    .map(String.init) ?? ""
}

nonisolated func relativeBackendEndpoint(
  path: String,
  params: [String: String?] = [:]
) throws -> String {
  guard var components = URLComponents(string: path),
    components.scheme == nil,
    components.host == nil,
    !path.hasPrefix("//"),
    !components.path.split(separator: "/").contains("..")
  else {
    throw APIError.invalidURL
  }
  components.path = "/" + components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  guard !components.path.isEmpty, components.path != "/" else {
    throw APIError.invalidURL
  }
  appendPercentEncodedQueryParams(to: &components, params: params)
  guard let endpoint = components.string else { throw APIError.invalidURL }
  return endpoint
}

nonisolated private func decodeOrUnwrapSync<T: Decodable>(from data: Data) throws -> T {
  let firstByte = firstNonWhitespaceByte(in: data)

  // 顶层数组场景直接解码目标类型，避免先解包 ApiResponse 再失败重试。
  if firstByte == UInt8(ascii: "[") {
    return try JSONDecoder().decode(T.self, from: data)
  }

  if firstByte == UInt8(ascii: "{") {
    do {
      let response = try JSONDecoder().decode(ApiResponse<T>.self, from: data)
      if response.success == false {
        throw APIError.serverMessage(response.localizedMessage ?? "Request failed")
      }
      if let wrappedData = response.data {
        return wrappedData
      }
      if let message = response.localizedMessage, !message.isEmpty {
        throw APIError.invalidResponse(message)
      }
    } catch let error as APIError {
      throw error
    } catch let error as DecodingError {
      if let response = try? JSONDecoder().decode(ApiResponse<JSONValue>.self, from: data),
        response.success == false
      {
        throw APIError.serverMessage(response.localizedMessage ?? "Request failed")
      }
      if let context = decodingContext(from: error), !context.codingPath.isEmpty {
        throw APIError.decodingError(error)
      }
    } catch {
      Logger.debug("[decodeOrUnwrap] unknown error: \(error)")
    }
  }

  return try JSONDecoder().decode(T.self, from: data)
}

nonisolated private func decodeActionResponseSync(from data: Data) throws -> (
  success: Bool, message: String?
) {
  // 仅零字节空 body 按旧契约兼容为成功；非空响应一律按严格 envelope 解码，畸形/错类型失败关闭。
  if data.isEmpty {
    return (true, nil)
  }
  return try decodeStrictActionResponseSync(from: data)
}

nonisolated private struct ActionResponse: Decodable {
  let success: Bool?
  let message: String?
  let message_i18n: String?

  var localizedMessage: String? { trimmedNonEmpty([message_i18n, message]) }
}

nonisolated private func requireSuccess(_ success: Bool?, message: String) throws {
  guard let success else { throw APIError.invalidResponse(message) }
  guard success else { throw APIError.serverMessage(message) }
}

nonisolated private func decodeStrictActionResponseSync(from data: Data) throws -> (
  success: Bool, message: String?
) {
  let response = try JSONDecoder().decode(ActionResponse.self, from: data)
  return (response.success ?? false, response.localizedMessage)
}

/// `/download/subtitle` 的成功标记和落盘路径。`data.files` 只写日志、不参与成功判定：
/// 形状不对或旧版没有这个字段时按空数组处理，不能把已经成功的下载判成失败。
nonisolated private func decodeSubtitleDownloadResponse(from data: Data) throws -> (
  success: Bool?, message: String?, files: [String]
) {
  struct Payload: Decodable {
    let files: [String]?
  }
  struct Response: Decodable {
    let success: Bool?
    let message: String?
    let message_i18n: String?
    let data: Payload?

    private enum CodingKeys: String, CodingKey {
      case success, message, message_i18n, data
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      // success / message 按严格合同解码：类型不对就是畸形响应，失败关闭。
      success = try container.decodeIfPresent(Bool.self, forKey: .success)
      message = try container.decodeIfPresent(String.self, forKey: .message)
      message_i18n = try container.decodeIfPresent(String.self, forKey: .message_i18n)
      // data 只是落盘路径（只写日志），形状不对不影响成功判定。
      data = try? container.decodeIfPresent(Payload.self, forKey: .data)
    }
  }
  let response = try JSONDecoder().decode(Response.self, from: data)
  return (
    response.success,
    trimmedNonEmpty([response.message_i18n, response.message]),
    response.data?.files ?? []
  )
}

/// 媒体服务器图片缩略：`/system/img/{proxy}` 从 v3.2.6 起接受 `maxWidth`，只改写 Emby/Jellyfin 的
/// `/Items/{id}/Images/...` 地址。新行为版本限制：版本读不出或无法解析时不追加参数，继续取原图。
nonisolated enum MediaServerImageThumbnail {
  static let minimumBackendVersion = "v3.2.6"
  /// 后端 `maxWidth` 的校验区间上限。
  static let maximumWidth = 2048

  static func supports(backendVersion: BackendVersion) -> Bool {
    BackendVersionGate.isAvailableForReading(since: minimumBackendVersion, version: backendVersion)
  }
}

@MainActor
class APIService: ObservableObject {
  private(set) lazy var authRecovery = AuthRecovery(service: self)
  private var permissionRefreshAfterDenial: Date?

  /// 旧任务可能晚于切换账号才结束。它读到的始终是发起请求的实例状态，不会跟随管理器换人。
  private(set) var session: APIServiceSessionState {
    didSet {
      if oldValue.currentUser?.avatar != session.currentUser?.avatar {
        avatarUpdates.send(session.currentUser?.avatar)
      }
      let changed = oldValue.backendVersion != backendVersion
      if changed || oldValue.ownership.credentialRejected != session.ownership.credentialRejected {
        activeAdminProxy?.memberConditionsChanged()
      }
      if changed || oldValue.canMaintainAccount != session.canMaintainAccount {
        writeConditionsChanged.send()
      }
      guard changed || oldValue.ownership.credentialRejected == true else { return }
      // 先让受影响的缓存失效，再通知页面重读。版本号相同但确认状态变化也可能改变权限范围。
      if changed {
        mediaServerThumbnailSupported = MediaServerImageThumbnail.supports(backendVersion: backendVersion)
        let old = AccessPolicy(user: oldValue.currentUser, version: oldValue.backendVersion)
        let current = accessPolicy
        if old.canReadSubscriptionCalendar != current.canReadSubscriptionCalendar {
          activeSessionScope?.subscriptionCalendarCache.invalidateAll()
        }
        let libraryReadChanged = old.canAccessLibraryForReading != current.canAccessLibraryForReading
        let libraryCheckChanged = old.canCheckLibraryExists != current.canCheckLibraryExists
          || old.canCheckMissingSeasons != current.canCheckMissingSeasons
        if libraryReadChanged {
          mediaServerConfigCache.invalidateAll()
        }
        activeSessionScope?.backendChanged(from: oldValue.backendVersion, to: backendVersion,
          siteSourceChanged: old.searchSiteSource != current.searchSiteSource,
          libraryReadChanged: libraryReadChanged,
          libraryCheckChanged: libraryCheckChanged)
      }
      // 拒绝时立即收回读取范围。页面等本次重登结束后统一更新，避免成功续期时先清空再重载。
      if session.ownership.credentialRejected != true { versionChanges.send(backendVersion) }
    }
  }
  /// 头像只在所属实例内刷新，不触发换票和会话持久化。
  private let avatarUpdates = PassthroughSubject<String?, Never>()
  var avatarChanges: AnyPublisher<String?, Never> { avatarUpdates.eraseToAnyPublisher() }

  func updateAvatar(_ avatar: String?) {
    guard isValid, let user = session.currentUser, user.avatar != avatar else { return }
    objectWillChange.send()
    session.currentUser = user.withAvatar(avatar)
  }

  /// 自动写入需在失去资格时立即撤销待发操作，包括凭据被拒后暂缓通知页面的阶段。
  private let writeConditionsChanged = PassthroughSubject<Void, Never>()
  var automaticWriteConditionsChanged: AnyPublisher<Void, Never> { writeConditionsChanged.eraseToAnyPublisher() }

  var backendVersion: BackendVersion { session.backendVersion }
  private let versionChanges = PassthroughSubject<BackendVersion, Never>()
  /// 会话版本变化时发出，包括版本号不变、只从待核实变为已确认。凭据被拒时先暂缓：
  /// 重登成功后发出新状态；重登失败而版本已变时，也会发出一次当前版本。
  /// 只关心版本号的订阅方要按 `readable` 去重。
  var backendVersionChanges: AnyPublisher<BackendVersion, Never> { versionChanges.eraseToAnyPublisher() }
  var popularSubscriptionAccessChanges: AnyPublisher<Bool, Never> {
    backendVersionChanges.map { [weak self] _ in self?.accessPolicy.canReadPopularSubscriptions == true }
      .prepend(accessPolicy.canReadPopularSubscriptions).removeDuplicates().dropFirst().eraseToAnyPublisher()
  }

  /// 规则读取权变化时发出，不含当前值。变为 `.pendingVersion` 表示当前凭据还没核实版本，不能沿用之前读到的规则。
  var ruleAccessChanges: AnyPublisher<AccessPolicy.RuleAccess, Never> {
    backendVersionChanges.compactMap { [weak self] _ in self?.accessPolicy.ruleAccess }
      .prepend(accessPolicy.ruleAccess).removeDuplicates().dropFirst().eraseToAnyPublisher()
  }
  weak var sessionManager: SessionManager?
  weak var backgroundLogin: (any AuthenticationOwner)?
  var authenticationOwner: (any AuthenticationOwner)? { backgroundLogin ?? sessionManager }

  private var activeAdminProxy: AdminSessionProxy?
  var adminSessionProxy: AdminSessionProxy? {
    guard isValid, !canRequestSuperUserEndpoints, currentUser != nil, let sessionManager else { return nil }
    if activeAdminProxy == nil { activeAdminProxy = AdminSessionProxy(member: self, manager: sessionManager) }
    return activeAdminProxy
  }

  func removingAccount(_ id: UUID) { activeAdminProxy?.removingAccount(id) }

  // 后台核实和查重只需要请求缓存。创建这些缓存不能启动页面预载、播放器或试看恢复。
  let subscriptionSnapshotCache = CoalescingCache<String, [Subscribe]>(
    ttl: 30,
    capacity: 1,
    renewsTTLOnAccess: false
  )
  private lazy var episodeTrialDownloadClientsCache: CoalescingCache<String, [DownloaderConf]> = {
    let downloadClientsCacheClock: () -> Date
    #if TESTING
      downloadClientsCacheClock = self.episodeTrialDownloadClientsCacheClock
    #else
      downloadClientsCacheClock = Date.init
    #endif
    return CoalescingCache(
      ttl: 60, capacity: 1, renewsTTLOnAccess: false, retainsExpiredValues: true,
      cancelsAbandonedLoads: true, now: downloadClientsCacheClock)
  }()
  /// 媒体服务器配置含密钥，只在内存里保存；读取不续期，到期后重新读取。播放失败时另行强制核对。
  private(set) lazy var mediaServerConfigCache = CoalescingCache<String, [MediaServerConf]>(
    ttl: 300, capacity: 2, renewsTTLOnAccess: false, now: { [weak self] in self?.mediaServerCacheTime ?? Date() })

  var mediaServerCacheTime: Date {
    #if TESTING
      if let mediaServerCacheTimeForTesting { return mediaServerCacheTimeForTesting }
    #endif
    return Date()
  }
  /// TMDB 的 key、接口地址和代理（单集对应补查用），同样只在内存里，读取不续期。
  let tmdbAccessCache = CoalescingCache<String, TmdbAccessSettings>(ttl: 300, capacity: 1, renewsTTLOnAccess: false)

  private func invalidateRequestCaches() {
    subscriptionSnapshotCache.invalidateAll()
    episodeTrialDownloadClientsCache.invalidateAll()
    mediaServerConfigCache.invalidateAll()
    tmdbAccessCache.invalidateAll()
  }

  #if TESTING
    var hasSessionScopeForTesting: Bool { activeSessionScope != nil }
  #endif
  private let sessionConfiguration: URLSessionConfiguration
  private var runtime: APIServiceSessionRuntime
  // 换票后，下载任务和跳转回调可能比旧传输活得更久。弱引用让它们自然释放，
  // 也让退出或换人时能撤销这个实例仍在使用的全部凭据和图片下载。
  private let previousCookieVaults = NSHashTable<ResourceCookieVault>.weakObjects()
  private var activeSessionScope: SessionScope?
  private var validity = CurrentValueSubject<Bool, Never>(true)
  var isValid: Bool { validity.value }
  var imageRedirectCoordinator: ProtectedImageRedirectCoordinator { runtime.imageRedirectCoordinator }
  var requestCookieVault: ResourceCookieVault { runtime.cookieVault }
  var sessionCookies: [HTTPCookie] { runtime.cookieVault.snapshot() }
  private var evidence: AccountCheck?
  private var settingsAttempt = UUID()
  // 启动流程消费一次本轮结论。临时失败也交给已有退避处理，避免启动页立即再探一次。
  private var startupSettings: Result<GlobalSettings, Error>?
  private var baseSettings: GlobalSettings?
  private var userSettings: GlobalSettings?
  private var baseRead: SharedAttempt<GlobalSettings>?
  #if TESTING
    var baseSettingsWaiters: Int { baseRead?.completion.waiterCount ?? 0 }
  #endif
  private var versionFailure: VerificationFailure?

  #if TESTING
    /// 单独布置测试用基础设置。登录、冷启动和换票测试仍走 SessionManager 的发布路径。
    var settingsForTesting: GlobalSettings? {
      get { settings }
      set {
        startupSettings = nil
        versionFailure = nil
        baseSettings = newValue
        userSettings = nil
        settingsAttempt = UUID()
        session.backendVersion = BackendVersion(newValue?.BACKEND_VERSION)
        settings = newValue
      }
    }

    /// 仅供旧页面 fixture 逐字段布置初始值。真实登录与探测始终由管理器切换实例。
    func configureFixture(_ next: APIServiceSessionState, cookies: [HTTPCookie]) {
      if session.instanceID != next.instanceID {
        invalidate()
        activeSessionScope = nil
        validity = CurrentValueSubject(true)
        baseSettings = nil
        userSettings = nil
        settings = nil
      }
      install(next, cookies: cookies, check: nil, probe: false)
    }

    /// 测试用：会话作用域里的播放协调器由测试创建（连媒体服务器、查 TMDB 走测试替身），详情页等经 `sessionScope` 拿到的就是它。
    var makePlaybackCoordinatorForTesting: (@MainActor (APIService) -> PlaybackCoordinator)?
    var episodeTrialDownloadClientsCacheClock: () -> Date = Date.init
    var mediaServerCacheTimeForTesting: Date?
    var authenticationRetryDelaysForTesting: [TimeInterval]? {
      get { authRecovery.delaysForTesting }
      set { authRecovery.delaysForTesting = newValue }
    }
    var beforeMediaPublicationForTesting: (@MainActor () async throws -> Void)?
    var isAuthenticationRetryScheduledForTesting: Bool { authRecovery.isRetryScheduled }
    func resetPermissionRefreshThrottleForTesting() { permissionRefreshAfterDenial = nil }
  #endif

  /// 后端确认的跨来源映射与名称识别的反向缓存按服务器隔离，换账号仍可复用。
  let mediaMappingStore: MediaMappingStore
  let recognitionRejectionStore: MediaRecognitionRejectionStore
  private let accountDataStore: AccountDataStore
  /// 绑定本会话实例的账号本地数据入口。实例失效后一律拒绝读写。
  private(set) lazy var accountData = AccountDataScope(apiService: self, store: accountDataStore)

  var baseURL: String { session.baseURL }
  var token: String? { session.token }
  var currentUser: Token? { session.currentUser }

  /// 冷启动只有 token、`/user/current` 尚未恢复资料时，账号偏好仍需稳定的存储键。
  /// 只接受能与这份 token 一起恢复的本地用户。该回退用于定位偏好，不能据此授予权限。
  var profileKey: String? {
    guard isValid else { return nil }
    if let key = session.profileKey { return key }
    guard let token, !token.isEmpty, let stored = sessionManager?.store.loadStoredCurrentUser(),
      let matching = stored.withRestoredAccessToken(token) else { return nil }
    return APIServiceSessionState.profile(baseURL: baseURL, user: matching)
  }

  /// 冷启动时 settings 可只有上次的版本号。需要真实配置的消费者等基础设置发布后再用合并值。
  var loadedSettings: GlobalSettings? { baseSettings == nil ? nil : settings }
  var backendEdition: MoviePilotEdition { settings?.edition ?? .standard }

  private var mediaServerSelectionObservation: AnyCancellable?
  private let mediaServerChanges = PassthroughSubject<Void, Never>()
  var mediaServerAvailabilityChanges: AnyPublisher<Void, Never> {
    mediaServerChanges.eraseToAnyPublisher()
  }

  /// 标准版内置本地媒体库的起始版本。Lite 没有本地库，不能只看版本号。
  nonisolated static let localMediaServerMinimumVersion = "v3.4.0"

  /// 冷启动缓存只有数字版本，等基础设置确认发行版后才接纳内置库。
  private(set) var supportsLocalMediaServer = false

  @Published private(set) var settings: GlobalSettings? {
    didSet {
      let useCacheSetting = settings?.GLOBAL_IMAGE_CACHE?.value == true
      self.useImageCache = useCacheSetting
      let supportsLocal = baseSettings?.edition == .standard
        && backendVersion.supportsReading(Self.localMediaServerMinimumVersion)
      guard supportsLocalMediaServer != supportsLocal else { return }
      supportsLocalMediaServer = supportsLocal
      // 同号发行版互换不会产生版本通知。先让旧目录和目标失效，再让已打开的页面重读。
      mediaServerConfigCache.invalidateAll()
      activeSessionScope?.reads.invalidateAll()
      activeSessionScope?.playbackServerReads.invalidateAll()
      activeSessionScope?.invalidateCardStatuses()
      if !supportsLocalMediaServer { activeSessionScope?.retireLocalMediaServer() }
      else { activeSessionScope?.favorites.availabilityChanged() }
      mediaServerChanges.send()
    }
  }
  @Published var useImageCache: Bool = false
  /// 图片 slot key 每次配置都会读门禁结果。初始化和会话版本变化时各算一次，不在 slot key 里重复判断版本。
  private var mediaServerThumbnailSupported = false
  var backendEndpoints: any BackendEndpointBuilding { backendVersion.endpoints }

  /// 非 TMDB 来源的共享映射起始版本；默认打开 TMDB 详情也以此能力为前提。
  nonisolated static let sharedMediaMappingMinimumVersion = "v3.2.7"

  /// 共享映射未命中后的按需识别/上报 API 起始版本。
  nonisolated static let mediaMappingMatchMinimumVersion = "v3.2.9"

  /// 非 TMDB 来源的共享映射从后端 v3.2.7 起才可用；版本读不出时按不可用处理。
  var supportsSharedMediaMapping: Bool {
    backendVersion.supportsReading(Self.sharedMediaMappingMinimumVersion)
  }

  /// 共享映射未命中后的按需查找从后端 v3.2.9 起才可用；版本读不出时按不可用处理。
  var supportsMediaMappingMatch: Bool {
    backendVersion.supportsReading(Self.mediaMappingMatchMinimumVersion)
  }

  /// 默认打开 TMDB 详情要求共享映射与按需识别/上报 API 同时可用（v3.2.9 起）：
  /// 映射未命中时由后端识别并尽力写回共享表，避免退回名称识别直查 TMDB。
  var supportsTMDBRecognitionReporting: Bool {
    supportsSharedMediaMapping && supportsMediaMappingMatch
  }

  var imageConfigurationIdentity: String {
    let bangumiProxyEnabled = settings?.BANGUMI_PROXY_ENABLE?.value == true
    return "\(baseURL)|\(useImageCache)|\(settings?.TMDB_IMAGE_DOMAIN ?? "")|\(bangumiProxyEnabled)|\(settings?.BANGUMI_IMAGE_DOMAIN ?? "")|\(mediaServerThumbnailSupported)|\(supportsLocalMediaServer)"
  }

  /// 接口缓存随会话作用域存活；尚未创建作用域时没有缓存可失效。
  private func invalidateSubscriptionCaches(removing target: SessionScope.RemovedSubscription? = nil) {
    subscriptionSnapshotCache.invalidateAll()
    activeSessionScope?.invalidateSubscriptionCaches(removing: target)
  }

  /// 会话快照内读取共享缓存：调用方每次挂起前后都校验任务取消与会话，旧会话的结果不会返回给调用者；
  /// 共享加载在真正发请求前也校验发起时的会话，排队期间切换账号时不会借用新会话的凭据执行。
  func sessionCachedValue<Key: Hashable & Sendable, Value: Sendable>(
    _ cache: CoalescingCache<Key, Value>,
    key: Key,
    forceRefresh: Bool = false,
    acceptsCachedValue: (Value) -> Bool = { _ in true },
    retainResult: Bool = true,
    onInvalidatedFailure: (Error) -> Void = { _ in },
    load: @escaping @MainActor () async throws -> Value
  ) async throws -> Value {
    let snapshot = sessionSnapshot()
    return try await cache.value(
      for: key,
      forceRefresh: forceRefresh,
      acceptsCachedValue: acceptsCachedValue,
      retainResult: retainResult,
      validate: { try validateSessionSnapshot(snapshot) },
      onInvalidatedFailure: onInvalidatedFailure
    ) { [weak self] in
      guard let self, self.isSessionUnchanged(from: snapshot) else { throw CancellationError() }
      return try await load()
    }
  }

  /// 仅用于换票时会作废在途加载的缓存。发送前等待换票导致的重建仍是首次读取。
  private func credentialBoundValue<Key: Hashable & Sendable, Value: Sendable>(
    _ cache: CoalescingCache<Key, Value>, key: Key, forceRefresh: Bool = false,
    verifiedSince: ContinuousClock.Instant? = nil,
    load: @escaping @MainActor (MPCachedRead) async throws -> Value
  ) async throws -> Value {
    var attempt = MPCachedRead.initial
    do {
      return try await sessionCachedValue(
        cache, key: key, forceRefresh: forceRefresh,
        acceptsCachedValue: { _ in verifiedSince.map { cache.wasVerified(for: key, since: $0) } ?? true },
        onInvalidatedFailure: { if $0 is RebuildAfterAuthentication { attempt = .replay } }
      ) { try await load(attempt) }
    } catch is RebuildAfterAuthentication {
      // 等待者恢复前会话已失效，缓存不会再重读。内部重建信号到此为止。
      throw CancellationError()
    }
  }

  func validateSessionSnapshot(_ snapshot: APIServiceSessionSnapshot) throws {
    try Task.checkCancellation()
    guard isSessionUnchanged(from: snapshot) else { throw CancellationError() }
  }

  required init(
    state: APIServiceSessionState, sessionConfiguration: URLSessionConfiguration,
    cookies: [HTTPCookie], mediaStores: ServerMediaStores, accountData: AccountDataStore
  ) {
    mediaMappingStore = mediaStores.mappings
    recognitionRejectionStore = mediaStores.rejections
    accountDataStore = accountData
    session = state
    self.sessionConfiguration = sessionConfiguration.copy() as! URLSessionConfiguration
    runtime = APIServiceSessionRuntime(
      identifier: state.imageNamespace, baseURL: state.baseURL, configuration: self.sessionConfiguration)
    runtime.imageDownloader.service = self
    mediaServerSelectionObservation = accountData.mediaServerSelectionChanges
      .sink { [weak self] address in
        guard let self, self.isValid, self.baseURL == address else { return }
        self.activeSessionScope?.mediaServerSelectionChanged(self.accountData.mediaServerSelection)
        self.mediaServerChanges.send()
      }
    mediaServerThumbnailSupported = MediaServerImageThumbnail.supports(backendVersion: state.backendVersion)
    if case .provisional(let version, _) = state.backendVersion {
      settings = GlobalSettings(BACKEND_VERSION: version.description)
    }
    if state.ownership.credentialRejected == true {
      runtime.cookieVault.revoke()
    } else {
      runtime.cookieVault.replace(with: cookies)
    }
  }

  // 显式非隔离析构。tvOS 18 的隔离析构回部署会在 TaskLocal 里释放未分配指针。
  nonisolated deinit {
    MainActor.assumeIsolated {
      activeAdminProxy?.stop()
      invalidateRequestCaches()
      activeSessionScope?.tearDown()
      cancelSessionTransports()
    }
  }

  var isLoggedIn: Bool {
    return token != nil
  }

  var canRequestSuperUserEndpoints: Bool {
    accessPolicy.isAdministrator
  }

  /// 只读当前会话的用户资料。冷启动由 SessionStore 恢复，只有令牌时等待用户探测。
  var currentUserName: String? { currentUser?.user_name }

  var accessPolicy: AccessPolicy {
    AccessPolicy(user: currentUser, version: backendVersion)
  }

  func sessionSnapshot() -> APIServiceSessionSnapshot {
    APIServiceSessionSnapshot(instanceID: session.instanceID)
  }

  func isSessionUnchanged(from snapshot: APIServiceSessionSnapshot) -> Bool {
    isValid && session.instanceID == snapshot.instanceID
  }

  /// 冻结操作只需收到一次失效通知。订阅前已经过期的快照也要立即结束等待。
  func sessionInvalidationPublisher(for snapshot: APIServiceSessionSnapshot) -> AnyPublisher<Void, Never> {
    validity.first { [weak self] valid in
      !valid || self?.session.instanceID != snapshot.instanceID
    }.map { _ in () }.eraseToAnyPublisher()
  }

  /// 切换账号或退出时同步撤销访问并拆除作用域。页面动画和异步任务仍可能持有客户端，不能等析构。
  func invalidate() {
    guard isValid else { return }
    validity.send(false)
    activeAdminProxy?.stop()
    activeAdminProxy = nil
    invalidateRequestCaches()
    resetVerification()
    activeSessionScope?.tearDown()
    cancelSessionTransports()
  }

  private func cancelSessionTransports() {
    runtime.cancel()
    previousCookieVaults.allObjects.forEach { $0.revoke() }
  }

  private func resetVerification() {
    authRecovery.reset()
    baseRead?.task.cancel()
    evidence = nil
    startupSettings = nil
    baseRead = nil
    versionFailure = nil
    settingsAttempt = UUID()
  }

  /// 实例不变时复用传输，已发出的请求继续使用原来的凭据。只有切换实例才撤销全部下载。
  func install(
    _ state: APIServiceSessionState, cookies: [HTTPCookie], check: AccountCheck?, probe: Bool
  ) {
    objectWillChange.send()
    if !probe {
      resetVerification()
      let old = runtime
      let sameInstance = session.instanceID == state.instanceID
      runtime = APIServiceSessionRuntime(
        identifier: state.imageNamespace, baseURL: state.baseURL, configuration: sessionConfiguration,
        reusing: sameInstance ? old : nil)
      runtime.imageDownloader.service = self
      runtime.cookieVault.replace(with: cookies)
      previousCookieVaults.add(old.cookieVault)
      subscriptionSnapshotCache.invalidateInFlight()
      activeSessionScope?.credentialChanged()
    }
    session = state
    applyCheck(check)
  }

  /// 归属和版本各自补核。仍有缺项时按退避规则重试，具体写入是否需要版本由操作决定。
  var needsVerification: Bool { session.ownership.pending || backendVersion.confirmed == nil }

  /// 自动重试次数用完后，网络故障仍然可能阻止账号或版本核实。
  var verificationInterrupted: Bool {
    authRecovery.lastFailureWasTemporary || (backendVersion.confirmed == nil && versionFailure != nil)
      || (session.ownership.pending && evidence?.owner == .unavailable)
  }

  func applyCheck(_ check: AccountCheck?) {
    guard let check else { return }
    evidence = check
    if check.publishesSettings || settings == nil {
      versionFailure = check.versionFailure
      if let basic = check.settings {
        startupSettings = .success(basic)
        publishSettings(basic)
      } else {
        startupSettings = check.versionFailure.map { .failure($0.underlying) }
      }
    }
    authRecovery.receivedCheck(retryAfter: check.retryAfter)
  }

  /// 单独刷新基础设置可能跨过归属接口的支持边界。先更新核对状态，再决定补查还是恢复后台工作。
  func installBaseSettings(_ basic: GlobalSettings?, state: APIServiceSessionState, failure: VerificationFailure?) {
    versionFailure = failure
    startupSettings = nil
    let changed = backendVersion != state.backendVersion
    if !session.ownership.pending && state.ownership.pending {
      evidence = AccountCheck(owner: .unavailable, settings: basic)
    }
    session = state
    evidence?.settings = basic
    if let basic { publishSettings(basic) }
    else if changed { objectWillChange.send() }
    authRecovery.receivedCheck(retryAfter: (failure?.underlying as? APIError)?.retryAfter)
    if needsVerification {
      authRecovery.schedule()
    } else if changed {
      resumeAccountWork()
    }
  }

  func markCredentialRejected(_ state: APIServiceSessionState) {
    session = state
    runtime.cookieVault.revoke()
    evidence = nil
  }

  func resetTrial() {
    activeSessionScope?.resetTrial(using: self)
  }

  /// 同一实例按需创建一次。先保存作用域再启动试看，避免启动回调再次访问这里时创建第二份服务。
  var sessionScope: SessionScope {
    precondition(backgroundLogin == nil)
    if let activeSessionScope { return activeSessionScope }
    let scope = SessionScope(apiService: self)
    activeSessionScope = scope
    if isValid { scope.episodeTrial.activate() } else { scope.tearDown() }
    return scope
  }

  var mediaPreloader: MediaPreloader { sessionScope.mediaPreloader }

  var imageWarmer: MPImageWarmer { sessionScope.imageWarmer }

  private func currentLease(resourceCookie: ResourceCookiePolicy = .include) -> APIServiceSessionLease {
    APIServiceSessionLease(
      credentialID: session.credentialID,
      baseURL: session.baseURL,
      token: session.token,
      runtime: runtime,
      resourceCookie: resourceCookie
    )
  }

  private func validate(
    _ lease: APIServiceSessionLease, receiving semantics: RequestSemantics? = nil, response: URLResponse? = nil
  ) throws {
    guard isValid else { throw CancellationError() }
    // 同一凭据的拒绝可能在换票失败后才到达。交给恢复任务判断退避，不放行其他旧响应。
    if let status = (response as? HTTPURLResponse)?.statusCode, status == 401 || status == 403,
      lease.runtime === runtime, authRecovery.hasRecoveryAttempt { return }
    // 换票和凭据拒绝阻止继续发送，已经发出的写入仍按发送时的约定处理回执。
    if semantics?.isMutation == true { return }
    guard session.ownership.credentialRejected != true, lease.runtime.transport === runtime.transport,
      semantics != nil || lease.runtime === runtime else { throw CancellationError() }
  }

  func refreshCurrentUserForStartup() async {
    await verifyAccount(.startup)
  }

  /// 普通 MP 业务接口使用 Bearer。固定地址和正文直接复用，依赖版本的读取在每次发送前构造地址。
  func bearerRequest(
    endpoint: String,
    semantics: RequestSemantics = .read,
    body: Data? = nil,
    timeoutInterval: TimeInterval? = nil,
    requiring requirement: MutationRequirement = .fixed
  ) async throws -> Data {
    try await bearerRequest(semantics: semantics, body: body, timeoutInterval: timeoutInterval, requiring: requirement) {
      endpoint
    }
  }

  func bearerRequest(
    semantics: RequestSemantics = .read,
    body: Data? = nil,
    timeoutInterval: TimeInterval? = nil,
    requiring requirement: MutationRequirement = .fixed,
    cachedRead: MPCachedRead? = nil,
    preserveRecoveryFailure: Bool = false,
    acceptsEmptyAction: Bool = false,
    endpoint: () throws -> String
  ) async throws -> Data {
    try await performMPRequest(
      authentication: .bearer, semantics: semantics, requiring: requirement, cachedRead: cachedRead,
      preserveRecoveryFailure: preserveRecoveryFailure
    ) {
      let lease = currentLease()
      let outcome = try await performRequest(
        endpoint: try endpoint(), semantics: semantics, body: body, timeoutInterval: timeoutInterval,
        lease: lease, requireCurrentLease: true)
      switch outcome {
      case .body(let data):
        if lease.token != nil, await Self.acceptedBusinessResponse(data, acceptsEmptyAction: acceptsEmptyAction) {
          authRecovery.businessSucceeded(credential: lease.credentialID)
        }
        try validate(lease, receiving: semantics)
        return data
      case .challenge(let challenge):
        throw MPRequestRejection(
          status: challenge.statusCode, failure: challenge.apiError, vault: lease.runtime.cookieVault,
          messages: challenge.messages)
      }
    }
  }

  /// 只核对 JSON 结构和业务成功标记。列表不构造元素，避免在主线程解析大响应。
  @concurrent
  private nonisolated static func acceptedBusinessResponse(_ data: Data, acceptsEmptyAction: Bool) async -> Bool {
    if data.isEmpty { return acceptsEmptyAction }
    struct Receipt: Decodable {
      let accepted: Bool

      init(from decoder: Decoder) throws {
        if (try? decoder.unkeyedContainer()) != nil {
          accepted = true
        } else {
          accepted = try ActionResponse(from: decoder).success != false
        }
      }
    }
    return (try? JSONDecoder().decode(Receipt.self, from: data))?.accepted == true
  }

  func probeCurrentUser() async -> AuthRecovery.Probe {
    // 任一资源请求都可能加入在途探测。探测不带旧资源令牌，让 MP 随有效的 Bearer 签发新令牌。
    let lease = currentLease(resourceCookie: .renew)
    do {
      let outcome = try await performRequest(
        endpoint: "/user/current",
        semantics: .freshRead,
        body: nil, timeoutInterval: 5,
        lease: lease,
        requireCurrentLease: true
      )
      switch outcome {
      case .body(let data):
        let response = try await decodeOrUnwrap(CurrentUserResponse.self, from: data)
        guard let accessToken = lease.token, !accessToken.isEmpty else { return .rejected }
        return .valid(response.token(accessToken: accessToken))
      case .challenge(let challenge):
        switch CredentialRejection(currentUser: challenge, policy: accessPolicy) {
        case .credentialRejected:
          return .rejected
        case .businessRejected:
          return .unavailable(APIError.confirmedForbidden(
            statusCode: challenge.statusCode, message: challenge.message))
        case .noConclusion:
          return .unavailable(challenge.apiError)
        }
      }
    } catch {
      return .unavailable(error)
    }
  }

  /// 拒绝时先收回读取范围。只有换票未成功才向页面发布降级，避免先清空再重载。
  func publishCredentialRejection(from previous: BackendVersion, credential: UUID) {
    guard isValid, session.credentialID == credential, session.ownership.credentialRejected == true,
      previous != backendVersion else { return }
    objectWillChange.send()
    versionChanges.send(backendVersion)
  }

  /// 卡片角标只是辅助显示，认证挑战交给正常页面请求处理，不主动重登。
  func fetchMediaCardStatuses(_ queries: [MediaStatusQuery], timeout: TimeInterval) async throws -> [MediaCardStatus] {
    guard canReadCardStatus, (1...50).contains(queries.count) else { throw CancellationError() }
    let data = try await performRequest(
      endpoint: "/media/status", semantics: .queryPost, body: JSONEncoder().encode(queries),
      timeoutInterval: timeout, lease: currentLease(), requireCurrentLease: true
    ).bodyWithoutRecovery()
    let results = try await decodeOrUnwrap([MediaCardStatus].self, from: data)
    guard results.count == queries.count else { throw APIError.invalidResponse("媒体状态响应数量不匹配") }
    return results
  }

  private enum RequestOutcome {
    case body(Data)
    case challenge(MPAuthenticationChallenge)

    func bodyWithoutRecovery() throws -> Data {
      switch self {
      case .body(let data): return data
      case .challenge(let challenge): throw challenge.apiError
      }
    }
  }

  private func performRequest(
    endpoint: String,
    semantics: RequestSemantics,
    body: Data?,
    timeoutInterval: TimeInterval? = nil,
    lease: APIServiceSessionLease,
    requireCurrentLease: Bool
  ) async throws -> RequestOutcome {
    try Task.checkCancellation()
    if requireCurrentLease {
      try validate(lease)
      if semantics.isMutation && !session.canMaintainAccount { throw OwnershipUnconfirmed.pending }
    }
    let request = try buildRequest(
      endpoint: endpoint,
      semantics: semantics,
      body: body,
      timeoutInterval: timeoutInterval,
      lease: lease
    )
    let (data, response) = try await send(
      request,
      lease: lease,
      requireCurrentLease: requireCurrentLease,
      semantics: semantics
    )
    guard let httpResponse = response as? HTTPURLResponse else { throw APIError.invalidResponse("无效响应") }
    if let challenge = try handleHTTPResponse(
      httpResponse,
      data: data,
      endpoint: endpoint,
      lease: lease,
      requireCurrentLease: requireCurrentLease
    ) {
      return .challenge(challenge)
    }
    if requireCurrentLease { try validate(lease, receiving: semantics) }
    return .body(data)
  }

  /// 可选插件不参与登录恢复。复用本账号的传输和重定向限制，凭据变化后丢弃回包。
  func trialPluginRequest(_ route: TrialStreamClient.Route, body: Data? = nil, credential: UUID,
    timeout: TimeInterval = 5) async throws -> Data {
    guard TrialStreamClient.eligible(self), session.credentialID == credential else { throw CancellationError() }
    let lease = currentLease()
    guard lease.token != nil else { throw CancellationError() }
    let result = try await performRequest(endpoint: route.endpoint,
      semantics: route.semantics, body: body, timeoutInterval: timeout, lease: lease, requireCurrentLease: true)
    guard TrialStreamClient.eligible(self), session.credentialID == credential else { throw CancellationError() }
    // 整理交接至多带 100 万个 BT v1 分片的 Base64 摘要。
    let limit = route == .handoff ? 27 * 1024 * 1024 : (route == .installed ? 4 * 1024 * 1024 : 64 * 1024)
    let data = try result.bodyWithoutRecovery()
    guard data.count <= limit else { throw APIError.invalidResponse("边下边播响应过大") }
    return data
  }

  /// 只用本次登录在 MP 的固定文件接口读整理结果。插件短票不随请求发出。
  func readTrialRange(_ file: TrialFile, range: Range<Int64>, credential: UUID) async throws -> Data {
    try Task.checkCancellation()
    guard TrialStreamClient.eligible(self), session.credentialID == credential,
      range.lowerBound >= 0, range.upperBound <= file.size, !range.isEmpty,
      Int64(range.count) <= TrialFile.maximumChunkBytes
    else { throw CancellationError() }
    let lease = currentLease()
    try validate(lease)
    guard lease.token != nil else { throw CancellationError() }
    var request = try buildRequest(endpoint: "/storage/download", semantics: .queryPost,
      body: file.item.storageRequestBody(), timeoutInterval: 20, lease: lease)
    request.httpShouldHandleCookies = false
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
    let transfer = MPStorageTransfer(size: file.size, video: nil, range: range,
      redirect: redirectDelegate(for: request, lease: lease, semantics: .queryPost))
    let bytes = try await transfer.run(request, on: lease.runtime.discTransport)
    try validate(lease, receiving: .queryPost)
    return bytes
  }

  /// 只对已核实的本地文件开放。认证重发仅发生在收到任何文件字节之前。
  func readDiscFile(_ file: DiscFileItem, video: MPStorageTransfer.Video? = nil,
    authorize: @MainActor (_ renewed: Bool) async throws -> Void = { _ in }) async throws -> Data {
    guard file.isReadable, let size = file.size, video != nil || size <= DiscFileItem.metadataLimit,
      video == nil || file.name.lowercased().hasSuffix(".m2ts") else { throw DiscError.malformed }
    try video?.validate(size: size)
    let body = try file.storageRequestBody()
    let credential = session.credentialID
    return try await performMPRequest(authentication: .bearer, semantics: .queryPost, preserveRecoveryFailure: true) {
      try Task.checkCancellation()
      try await authorize(credential != session.credentialID)
      try Task.checkCancellation()
      let lease = currentLease()
      try validate(lease)
      guard lease.token != nil else { throw DiscError.scope }
      var request = try buildRequest(endpoint: "/storage/download", semantics: .queryPost, body: body,
        timeoutInterval: 20, lease: lease)
      request.httpShouldHandleCookies = false
      request.cachePolicy = .reloadIgnoringLocalCacheData
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      if let video {
        // If-Range 失配会让 MP 返回整个文件。始终请求有限区间，交付前由 DiscRevision 核对版本。
        request.setValue("bytes=\(video.start)-\(video.range.upperBound - 1)", forHTTPHeaderField: "Range")
      }
      let transfer = MPStorageTransfer(size: size, video: video,
        redirect: redirectDelegate(for: request, lease: lease, semantics: .queryPost))
      do {
        let data = try await transfer.run(request, on: lease.runtime.discTransport)
        try validate(lease, receiving: .queryPost)
        return data
      } catch DiscError.http(401) {
        throw MPRequestRejection(status: 401, failure: DiscError.http(401), vault: lease.runtime.cookieVault)
      }
    }
  }

  private func buildRequest(
    endpoint: String,
    semantics: RequestSemantics,
    body: Data?,
    timeoutInterval: TimeInterval? = nil,
    lease: APIServiceSessionLease
  ) throws -> URLRequest {
    guard let url = URL(string: "\(lease.baseURL)/api/v1\(endpoint)") else {
      throw APIError.invalidURL
    }
    var request = URLRequest(url: url)
    request.httpMethod = semantics.httpMethod
    switch semantics {
    case .freshRead, .openPlaybackSession, .mutation(method: "GET"): request.cachePolicy = .reloadIgnoringLocalCacheData
    default: break
    }
    if let token = lease.token {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    if let cookieHeader = lease.runtime.cookieVault.cookieHeader(for: url, excludingResource: lease.resourceCookie.excludesResource) {
      request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
    }
    request.setValue("zh-CN", forHTTPHeaderField: "X-MoviePilot-Locale")
    request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
    if case .authentication = semantics {
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    } else {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    request.httpBody = body
    if let timeoutInterval {
      request.timeoutInterval = timeoutInterval
    } else if endpoint == "/user/current" || endpoint == "/login/access-token" {
      request.timeoutInterval = 10
    }
    return request
  }

  private func send(
    _ request: URLRequest,
    lease: APIServiceSessionLease,
    requireCurrentLease: Bool,
    semantics: RequestSemantics
  ) async throws -> (Data, URLResponse) {
    let redirect = redirectDelegate(for: request, lease: lease, semantics: semantics)
    let result: (Data, URLResponse)
    do {
      result = try await lease.runtime.transport.data(for: request, delegate: redirect)
    } catch {
      // 会话切换和取消优先：换了会话的请求不该被报成「跳转被拒绝」。
      if requireCurrentLease, !isValid || (!semantics.isMutation && session.credentialID != lease.credentialID) {
        throw CancellationError()
      }
      try Task.checkCancellation()
      throw Self.transportFailure(error, redirect: redirect)
    }
    try Task.checkCancellation()
    if requireCurrentLease { try validate(lease, receiving: semantics, response: result.1) }
    if let failure = redirect.failure(for: result.1) {
      throw APIError.untrustedRedirect(failure)
    }
    return result
  }

  private static func transportFailure(_ error: Error, redirect: RequestRedirectDelegate) -> Error {
    if let failure = redirect.failure(on: error) { return APIError.untrustedRedirect(failure) }
    if error is CancellationError || (error as? URLError)?.code == .cancelled { return CancellationError() }
    return APIError.networkError(error)
  }

  /// 主 API 通道的跳转规则：只在同一个 API 边界内跟随，凭据按跳转目标重算。
  /// 越界一律拒绝（见 `RequestRedirectPolicy`），不依赖系统默认的跨主机凭据处理和 301/302/303 改方法。
  private func redirectDelegate(
    for request: URLRequest,
    lease: APIServiceSessionLease,
    semantics: RequestSemantics
  ) -> RequestRedirectDelegate {
    RequestRedirectDelegate(
      template: request,
      semantics: semantics,
      boundary: .moviePilot(baseURL: lease.baseURL),
      credentials: { [vault = lease.runtime.cookieVault, token = lease.token, exclude = lease.resourceCookie.excludesResource] url in
        var headers: [String: String] = [:]
        if let token { headers["Authorization"] = "Bearer \(token)" }
        if let cookie = vault.cookieHeader(for: url, excludingResource: exclude) {
          headers["Cookie"] = cookie
        }
        return headers
      },
      mayRedirect: { [vault = lease.runtime.cookieVault] in !vault.isRevoked },
      // 反代可能在 3xx 上换 Cookie，下一跳要带新的；先吃进库再重算凭据。
      onRedirectResponse: { [vault = lease.runtime.cookieVault] response, source in
        vault.update(from: response, for: source)
      }
    )
  }

  private func handleHTTPResponse(
    _ response: HTTPURLResponse,
    data: Data,
    endpoint: String,
    lease: APIServiceSessionLease,
    requireCurrentLease: Bool
  ) throws -> MPAuthenticationChallenge? {
    let success = (200...299).contains(response.statusCode)
    let errorPayload = success ? nil : Self.decodeErrorPayload(from: data)
    let failure = success ? nil : Self.httpError(response, payload: errorPayload,
      isTrialOpen: endpoint == TrialStreamClient.Route.open.endpoint)
    // 核对被限流时只记录冷却时间，不让该响应替换当前的资源 Cookie。
    if let failure, failure.retryAfter != nil,
      endpoint == "/user/current" || endpoint == "/system/global?token=moviepilot" {
      throw failure
    }
    if response.statusCode != 401, response.statusCode != 403, lease.resourceCookie != .renew || success,
      let responseURL = response.url {
      lease.runtime.cookieVault.update(from: response, for: responseURL)
    }
    guard let failure else { return nil }
    if response.statusCode == 401 || response.statusCode == 403 {
      if endpoint == "/login/access-token", response.statusCode == 401 {
        if response.value(forHTTPHeaderField: "X-MFA-Required")?.lowercased() == "true"
          || Self.containsAuthenticationMessage(
            errorPayload,
            candidates: ["需要二次验证", "two-step verification is required", "需要二次驗證"]
          )
        {
          throw APIError.mfaUnsupported
        }
        if Self.isDefinitiveCredentialRejection(errorPayload) {
          throw APIError.credentialsRejected
        }
      }
      if requireCurrentLease {
        if authenticationOwner?.candidate != nil && !authRecovery.isRenewing {
          throw CancellationError()
        }
        return MPAuthenticationChallenge(response: response, messages: errorPayload?.allMessages ?? [])
      }
    } else {
      Logger.error("HTTP \(response.statusCode): \(redactedEndpointForLogging(endpoint))")
    }
    throw failure
  }

  private static func httpError(_ response: HTTPURLResponse, payload: ErrorPayload?, isTrialOpen: Bool = false) -> APIError {
    .httpStatus(
      statusCode: response.statusCode, message: payload?.localizedMessage,
      retryAfter: response.statusCode == 429 || (isTrialOpen && [409, 503].contains(response.statusCode)) ? retryDate(response) : nil)
  }

  private struct ErrorPayload: Decodable {
    let message: String?
    let message_i18n: String?
    let detail: String?
    let detail_i18n: String?

    var localizedMessage: String? {
      trimmedNonEmpty([message_i18n, detail_i18n, message, detail])
    }

    var allMessages: [String] {
      [message_i18n, detail_i18n, message, detail].compactMap {
        trimmedNonEmpty([$0])
      }
    }
  }

  private static func decodeErrorPayload(from data: Data) -> ErrorPayload? {
    try? JSONDecoder().decode(ErrorPayload.self, from: data)
  }

  private static func isDefinitiveCredentialRejection(_ payload: ErrorPayload?) -> Bool {
    containsAuthenticationMessage(
      payload,
      candidates: [
        "用户名或密码错误",
        "incorrect username or password",
        "使用者名稱或密碼錯誤",
      ]
    )
  }

  private static func containsAuthenticationMessage(
    _ payload: ErrorPayload?,
    candidates: [String]
  ) -> Bool {
    guard let payload else { return false }
    let normalizedCandidates = candidates.map { $0.lowercased() }
    return payload.allMessages.contains { message in
      let normalizedMessage = message.lowercased()
      return normalizedCandidates.contains { normalizedMessage.contains($0) }
    }
  }

  func buildEndpoint(path: String, params: [String: String?] = [:]) throws -> String {
    guard var components = URLComponents(string: path) else {
      throw APIError.invalidURL
    }
    // 保留 path 中可能已存在的查询参数
    appendPercentEncodedQueryParams(to: &components, params: params)
    guard let endpoint = components.string else {
      throw APIError.invalidURL
    }
    return endpoint
  }

  /// 媒体身份端点：v3 是 `/{prefix}/{media_id}?media_source=`，v2 是 `/{prefix}/{source}:{id}`。
  private func endpointForMediaIdentity(
    pathPrefix: String,
    identity: MediaIdentity,
    extraParams: [String: String?] = [:],
    suffix: String = ""
  ) throws -> String {
    let spec = try backendEndpoints.mediaIdentityEndpoint(
      pathPrefix: pathPrefix,
      identity: identity,
      extraParams: extraParams,
      suffix: suffix
    )
    return try buildEndpoint(path: spec.path, params: spec.params)
  }

  private func endpointForMediaIdentity(
    pathPrefix: String,
    media: MediaInfo,
    extraParams: [String: String?] = [:],
    suffix: String = ""
  ) throws -> String {
    guard let identity = media.identity else { throw APIError.invalidURL }
    return try endpointForMediaIdentity(
      pathPrefix: pathPrefix,
      identity: identity,
      extraParams: extraParams,
      suffix: suffix
    )
  }

  // MARK: - Helpers

  /// 列表先解码成可跨执行器传递的值，回到当前会话后才构造页面对象或写入缓存。
  func decodeListResponse<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws -> T {
    let snapshot = sessionSnapshot()
    let credential = session.credentialID
    let result: Result<T, Error> = await Self.decodeListPayload(from: data)
    try validateDecodedResponse(snapshot, credential: credential)
    return try result.get()
  }

  @concurrent
  private nonisolated static func decodeListPayload<T: Decodable & Sendable>(from data: Data) async -> Result<T, Error> {
    Result {
      try Task.checkCancellation()
      return try decodeOrUnwrapSync(from: data)
    }
  }

  func decodeOrUnwrap<T: Decodable>(
    _ type: T.Type,
    from data: Data
  ) async throws -> T {
    let snapshot = sessionSnapshot()
    let credential = session.credentialID
    let decoded: T
    if type == MediaInfo.self {
      let mappedMedia = try await decodeMediaInfoInBackground(from: data)
      guard let mapped = mappedMedia as? T else {
        throw APIError.decodingError(
          DecodingError.typeMismatch(
            T.self,
            DecodingError.Context(
              codingPath: [], debugDescription: "Failed to map MediaInfoJSON to \(T.self)")
          ))
      }
      decoded = mapped
    } else if type == [MediaInfo].self {
      let mappedMedia = try await decodeMediaInfoArrayInBackground(from: data)
      guard let mapped = mappedMedia as? T else {
        throw APIError.decodingError(
          DecodingError.typeMismatch(
            T.self,
            DecodingError.Context(
              codingPath: [], debugDescription: "Failed to map [MediaInfoJSON] to \(T.self)")
          ))
      }
      decoded = mapped
    } else {
      decoded = try decodeOrUnwrapSync(from: data)
    }
    #if TESTING
      if type == MediaInfo.self || type == [MediaInfo].self {
        try await beforeMediaPublicationForTesting?()
      }
    #endif
    try validateDecodedResponse(snapshot, credential: credential)
    return decoded
  }

  private func validateDecodedResponse(_ snapshot: APIServiceSessionSnapshot, credential: UUID) throws {
    try validateSessionSnapshot(snapshot)
    if session.ownership.pending, session.credentialID != credential { throw CancellationError() }
  }

  /// 仅对 MediaInfo 热路径做后台解码，避免主线程解析大 JSON。
  private func decodeMediaInfoInBackground(from data: Data) async throws -> MediaInfo
  {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<MediaInfo, Error>) in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let raw: MediaInfoJSON = try decodeOrUnwrapSync(from: data)
          continuation.resume(returning: MediaInfo(json: raw))
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  /// 仅对 MediaInfo 列表热路径做后台解码，缓解分页加载时的主线程压力。
  private func decodeMediaInfoArrayInBackground(from data: Data)
    async throws -> [MediaInfo]
  {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<[MediaInfo], Error>) in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let raw: [MediaInfoJSON] = try decodeOrUnwrapSync(from: data)
          let mapped = raw.map { MediaInfo(json: $0) }
          continuation.resume(returning: mapped)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  static let permissionDenials: Set<String> = ["用户权限不足", "Insufficient user permissions", "使用者權限不足"]

  /// 用户操作收到功能权限 403 时，按切换 Tab 的方式在后台刷新一次权限。原请求照常返回拒绝。
  /// 权限指纹变了由提交点换人；刷新失败不清空现有权限。后台请求不触发，同一实例 30 秒内只刷新一次。
  func refreshPermissionsAfterDenial(messages: [String]) {
    // MP app/api/dependencies/auth.py 和 app/locales 的功能权限拒绝。所有权等其他 403 不刷新。
    guard SessionOperation.challengeTrigger == .challenge,
      messages.contains(where: Self.permissionDenials.contains) else { return }
    let now = Date()
    if let last = permissionRefreshAfterDenial, now.timeIntervalSince(last) < 30 { return }
    permissionRefreshAfterDenial = now
    validateTokenSilently(.tabChange)
  }

  /// 回前台或切换 Tab 后在后台核对用户和权限。短时失败只安排重试，不能据此撤销已核实的归属。
  /// 主凭据明确被拒绝时才尝试用保存的凭据恢复登录。
  func validateTokenSilently(_ trigger: VerificationTrigger = .foreground) {
    guard isValid, isLoggedIn else { return }
    let credential = session.credentialID
    Task { [weak self] in
      guard let self, session.credentialID == credential else { return }
      await verifyAccount(trigger)
    }
  }

  /// 对应 Web 登录页 `MoviePilot-Frontend/src/pages/login.vue`。
  /// 登录请求使用独立传输，不携带当前账号的 Bearer 或 Cookie。这里只返回候选结果，
  /// 由 `SessionManager.login` 复核后一次提交，避免传输已切换而登录记录仍属于原账号。
  func performLoginRequest(
    username: String,
    password: String,
    serverURL: String? = nil,
    fromLoginPage: Bool, attempt: UUID
  ) async throws -> APIServiceLoginResult {
    guard let targetBaseURL = SessionStore.normalizedBaseURL(serverURL ?? baseURL) else {
      throw APIError.invalidURL
    }
    let startingEpoch = session.credentialID
    guard isValid else { throw CancellationError() }
    let candidateRuntime = APIServiceSessionRuntime(
      baseURL: targetBaseURL, configuration: sessionConfiguration)
    defer { candidateRuntime.cancel() }
    guard let encodedUsername = encodeURIComponent(username),
      let encodedPassword = encodeURIComponent(password)
    else {
      throw APIError.unknown
    }
    let formBody = "username=\(encodedUsername)&password=\(encodedPassword)"
    guard let bodyData = formBody.data(using: .utf8) else {
      throw APIError.unknown
    }

    let candidateLease = APIServiceSessionLease(
      credentialID: startingEpoch,
      baseURL: targetBaseURL,
      token: nil,
      runtime: candidateRuntime
    )
    let data = try await performRequest(
      endpoint: "/login/access-token",
      semantics: .authentication(fromLoginPage: fromLoginPage),
      body: bodyData,
      lease: candidateLease,
      requireCurrentLease: false
    ).bodyWithoutRecovery()
    let tokenResponse: Token
    do {
      tokenResponse = try JSONDecoder().decode(Token.self, from: data)
    } catch {
      if let failure = try? JSONDecoder().decode(ActionResponse.self, from: data),
        failure.success == false {
        throw APIError.serverMessage(failure.localizedMessage ?? "服务器拒绝登录")
      }
      // 反向代理的登录页、地址不是 MoviePilot 时这里解不出来；原始 DecodingError 的默认描述是英文，不给用户看。
      throw APIError.decodingError(error)
    }
    guard isValid, session.credentialID == startingEpoch, authenticationOwner?.candidate == attempt else {
      throw CancellationError()
    }
    guard !tokenResponse.access_token.isEmpty else { throw APIError.unauthorized }
    let authorized = APIServiceSessionLease(
      credentialID: startingEpoch, baseURL: targetBaseURL, token: tokenResponse.access_token, runtime: candidateRuntime)
    let check = await readAccount(using: authorized, previous: nil, candidate: true)
    return APIServiceLoginResult(
      token: tokenResponse,
      baseURL: targetBaseURL,
      cookies: candidateRuntime.cookieVault.snapshot(), check: check
    )
  }

  /// 获取媒体统计数据
  /// - 对应前端: MoviePilot-Frontend/src/views/dashboard/AnalyticsMediaStatistic.vue
  /// - 应用场景: 首页仪表盘展示各类媒体的数量统计。
  func fetchStatistic() async throws -> Statistic {
    let data = try await bearerRequest(endpoint: "/dashboard/statistic", semantics: .freshRead)
    return try await decodeOrUnwrap(Statistic.self, from: data)
  }

  /// 获取存储空间信息
  /// - 对应前端: MoviePilot-Frontend/src/views/dashboard/AnalyticsStorage.vue
  /// - 应用场景: 首页仪表盘展示磁盘/网盘的存储使用情况。
  func fetchStorage() async throws -> Storage {
    let data = try await bearerRequest(endpoint: "/dashboard/storage", semantics: .freshRead)
    return try await decodeOrUnwrap(Storage.self, from: data)
  }

  /// 获取下载器实时信息
  /// - 对应前端: MoviePilot-Frontend/src/views/dashboard/AnalyticsSpeed.vue
  /// - 应用场景: 首页仪表盘展示当前下载速度与任务信息。
  func fetchDownloaderInfo() async throws -> DownloaderInfo {
    let data = try await bearerRequest(endpoint: "/dashboard/downloader")
    return try await decodeOrUnwrap(DownloaderInfo.self, from: data)
  }

  /// 基础设置中的版本决定请求协议。不能等用户设置返回才发布，否则这段时间内的保存请求
  /// 可能选错正文格式，搜索也可能用错 HTTP 方法。较新的基础设置还会使旧的用户设置合并失效。
  private func publishSettings(_ basic: GlobalSettings) {
    settingsAttempt = UUID()
    if baseSettings?.edition != basic.edition { userSettings = nil }
    baseSettings = basic
    var merged = basic
    if let userSettings { merged.mergeUserSettings(userSettings) }
    settings = merged
  }

  /// 获取全局设置，包括 TMDB 图片域名和图片缓存开关。对应 Web 的 `src/utils/globalSetting.ts`。
  /// 只有启动或登录后的首次加载复用核对结果。回前台和设置页刷新不消费后台探测留下的结果。
  func fetchSettings(reusingStartup: Bool = false) async throws -> GlobalSettings {
    guard isValid else { throw CancellationError() }
    let lease = currentLease()
    let basic: GlobalSettings
    let prepared = startupSettings
    startupSettings = nil
    if reusingStartup, let prepared {
      basic = try prepared.get()
    } else {
      let started = settingsAttempt
      do {
        basic = try await loadBaseSettings(using: lease)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        guard isValid, lease.runtime === runtime, settingsAttempt == started else { throw CancellationError() }
        try sessionManager?.acceptBaseSettings(nil, from: self, credential: lease.credentialID,
          failure: Self.verificationFailure(error))
        throw error
      }
      guard isValid, lease.runtime === runtime, let sessionManager else { throw CancellationError() }
      if settingsAttempt == started {
        try sessionManager.acceptBaseSettings(basic, from: self, credential: lease.credentialID)
      } else if backendVersion != BackendVersion(basic.BACKEND_VERSION) {
        throw CancellationError()
      }
    }
    guard isValid, lease.runtime === runtime else { throw CancellationError() }
    guard token != nil else { return basic }
    var attempt = settingsAttempt
    var userLease = lease
    do {
      let data = try await bearerRequest {
        // 仅重发用户设置。重登已提交基础设置，合并须以本次实际发送时的版本为准。
        attempt = settingsAttempt
        userLease = currentLease()
        return "/system/global/user"
      }
      let user = try await decodeOrUnwrap(GlobalSettings.self, from: data)
      guard isValid, userLease.runtime === runtime, attempt == settingsAttempt else { throw CancellationError() }
      userSettings = user
      var merged = baseSettings ?? basic
      merged.mergeUserSettings(user)
      settings = merged
      return merged
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      guard isValid, userLease.runtime === runtime, attempt == settingsAttempt else { throw CancellationError() }
      Logger.warning("[Session] 无法读取用户设置")
      return baseSettings ?? basic
    }
  }

  /// 获取系统环境变量
  func fetchSystemEnv() async throws -> SystemEnv {
    let data = try await bearerRequest(endpoint: "/system/env")
    return try await decodeOrUnwrap(SystemEnv.self, from: data)
  }

  /// MoviePilot 的 TMDB 访问配置（key、接口地址、语言、网络代理），单集对应直接请求 TMDB 补查时用。
  /// 系统配置接口只有管理员能读，回包里还有其他密码，只解码这几项；只在会话作用域的内存里缓存几分钟。
  func fetchTmdbAccess() async throws -> TmdbAccess {
    let settings = try await sessionCachedValue(tmdbAccessCache, key: "tmdb") { [weak self] in
      guard let self else { throw CancellationError() }
      let data = try await self.bearerRequest(endpoint: "/system/env")
      return try await self.decodeOrUnwrap(TmdbAccessSettings.self, from: data)
    }
    return try settings.access.get()
  }

  /// 搜索通用媒体信息
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SearchBarDialog.vue (path: '/browse/media/search')
  /// - 应用场景: 聚合搜索页面的“电影”和“电视剧”分类结果展示。前端路由 /browse/ 后接的部分即为 API 路径。
  /// - `count` 不传时用后端默认的每页 8 条。同一次搜索翻页要一直传同一个值。
  func searchMedia(
    query: String,
    page: Int = 1,
    count: Int? = nil,
    source: MediaSearchSource? = nil
  ) async throws -> [MediaInfo] {
    let data = try await bearerRequest {
      try buildEndpoint(path: "/media/search", params: [
        "type": "media", "title": query, "page": String(page), "count": count.map(String.init),
        backendEndpoints.mediaSourceQueryKey: source?.rawValue,
      ])
    }
    return try await decodeOrUnwrap([MediaInfo].self, from: data)
  }

  /// 归一化媒体类型名称，统一转换为 API 识别的 'movie' 或 'tv'
  func normalizeMediaType(_ type: String) -> String {
    let t = type.lowercased()
    if t == "电影" || t == "movie" { return "movie" }
    if t == "电视剧" || t == "剧集" || t == "tv" { return "tv" }
    return t
  }

  /// 查询非 TMDB 来源到 TMDB 的共享映射。
  ///
  /// 未命中、共享识别未启用或后端版本不足时返回 `nil`；网络/解码/业务失败抛出。
  /// v3.2.9 起调用方继续按需查找，低版本回退名称识别。
  /// 确认到的关系写进 `MediaMappingStore`（30 天、按服务器隔离）；只有“没查到”才短暂记在接口缓存里。
  /// 每条读取路径都先查确认关系、再查未命中缓存，GET 晚到的空结果不会盖掉已确认的关系。
  /// `cacheOnly` 只读取本机确认关系，不发请求，也不重复发布映射通知。
  func fetchMediaMapping(
    identity: MediaIdentity,
    type: String,
    season: Int? = nil,
    cacheOnly: Bool = false
  ) async throws -> MediaMapping? {
    guard supportsSharedMediaMapping,
      let query = mediaMappingLookupQuery(identity: identity, type: type, season: season)
    else {
      return nil
    }

    let forwardKey = mediaMappingCacheKey(
      identity: MediaIdentity(source: query.source, mediaId: query.mediaId),
      type: query.mediaType,
      season: query.season)
    // 会话快照和服务器键一起冻结：读磁盘缓存期间切了服务器就不再继续，避免把新服务器的关系记到旧服务器名下；
    // 请求发出后会话才变的，结果仍只写给发起请求的那台服务器。
    let snapshot = sessionSnapshot()
    let serverKey = session.baseURL
    if let confirmed = await mediaMappingStore.confirmedMapping(
      forwardKey: forwardKey, serverKey: serverKey)
    {
      try validateSessionSnapshot(snapshot)
      return confirmed
    }
    try validateSessionSnapshot(snapshot)
    guard !cacheOnly else { return nil }
    let missCache = sessionScope.mediaMappingCache
    let entry = try await credentialBoundValue(missCache, key: forwardKey) { [weak self] attempt in
      guard let self else { throw CancellationError() }
      guard self.supportsSharedMediaMapping else { return .miss }
      let credential = self.session.credentialID
      let endpoint = try self.buildEndpoint(
        path: "/media/mapping",
        params: [
          "media_source": query.source,
          "media_id": query.mediaId,
          "type": query.mediaType,
          "season": query.season.map(String.init),
        ]
      )
      // 后端查询预算 0.8s；1.5s 与 Web 一致，超时后调用方继续按需查找或名称识别。
      let data = try await self.bearerRequest(timeoutInterval: 1.5, cachedRead: attempt) { endpoint }
      guard self.session.credentialID == credential else { throw CancellationError() }
      let mapping = try self.decodeOptionalOrUnwrap(MediaMapping.self, from: data)
      if let mapping {
        return await self.recordMapping(
          mapping, for: query, forwardKey: forwardKey, serverKey: serverKey, cache: missCache, snapshot: snapshot)
      }
      // 这条请求在途时，另一条路径（GET / POST）可能刚确认了关系：返回未命中前复查一次，
      // 让当前调用方也直接用上，不必等下一次读取。会话校验仍由外层缓存负责。
      if let confirmed = await self.mediaMappingStore.confirmedMapping(
        forwardKey: forwardKey, serverKey: serverKey)
      {
        return .mapping(confirmed)
      }
      return .miss
    }
    switch entry {
    case .mapping(let mapping): return mapping
    case .miss: return nil
    }
  }

  /// 两个读取入口确认关系后，清掉 GET、POST 未命中及本会话里可能已能匹配的卡片。
  private func recordMapping(
    _ mapping: MediaMapping, for query: MediaMappingLookupQuery, forwardKey: String, serverKey: String,
    cache: CoalescingCache<String, MediaMappingCacheEntry>, snapshot: APIServiceSessionSnapshot
  ) async -> MediaMappingCacheEntry {
    let stored = await mediaMappingStore.record(
      mapping, source: query.source, mediaID: query.mediaId, mediaType: query.mediaType,
      requestedSeason: query.season, serverKey: serverKey)
    cache.removeCachedValue(forKey: forwardKey)
    cache.removeCachedValue(forKey: "match|" + forwardKey)
    if isSessionUnchanged(from: snapshot), supportsMediaStatusMapping, MediaMapping.acceptsEcho(
      stored, source: query.source, mediaID: query.mediaId, mediaType: query.mediaType, requestedSeason: query.season
    ) {
      sessionScope.mappingDidResolve(
        identity: MediaIdentity(source: query.source, mediaId: query.mediaId), type: query.mediaType)
    }
    return .mapping(stored)
  }

  /// 条目能否按需查找：v3.2.9 起，且来源在后端有内置的 TMDB 转换、请求合法。
  func canRequestMediaMappingMatch(identity: MediaIdentity, type: String, season: Int?) -> Bool {
    mediaMappingMatchQuery(identity: identity, type: type, season: season) != nil
  }

  /// 共享映射未命中后按需查找 TMDB 关系（`POST /media/mapping/match`）。
  ///
  /// 返回 `nil` 表示后端完成查找后没有关系，或条目不能按需查找。
  /// 查找失败不写入缓存，用户下一次动作会重试；同时查找由后端合并，客户端不另做并发控制。
  /// 查到关系时和 GET 一样写进 `MediaMappingStore`，并清掉两条未命中缓存。
  func fetchMediaMappingMatch(
    identity: MediaIdentity,
    type: String,
    season: Int? = nil
  ) async throws -> MediaMapping? {
    guard let query = mediaMappingMatchQuery(identity: identity, type: type, season: season) else {
      return nil
    }

    let forwardKey = mediaMappingCacheKey(
      identity: MediaIdentity(source: query.source, mediaId: query.mediaId),
      type: query.mediaType,
      season: query.season)
    let snapshot = sessionSnapshot()
    let serverKey = session.baseURL
    // 本机有记录就不发 POST，包括 1 小时内的分季回退（这一季刚查过、只有整剧关系）。
    // 调用方拿到整剧回退时本来就不再发起按需查找，这里不区分。
    if let confirmed = await mediaMappingStore.confirmedMapping(
      forwardKey: forwardKey, serverKey: serverKey)
    {
      try validateSessionSnapshot(snapshot)
      return confirmed
    }
    try validateSessionSnapshot(snapshot)
    // Match 使用独立缓存键，避免 GET 的未命中缓存把后续 Match 结果挡掉。
    let key = "match|" + forwardKey
    let missCache = sessionScope.mediaMappingCache
    let entry = try await credentialBoundValue(missCache, key: key) { [weak self] attempt in
      guard let self else { throw CancellationError() }
      guard self.supportsMediaMappingMatch else { return .miss }
      let credential = self.session.credentialID
      let body = try JSONEncoder().encode(
        MediaMappingMatchBody(
          mediaSource: query.source,
          mediaId: query.mediaId,
          type: query.mediaType,
          season: query.season
        )
      )
      let data = try await self.bearerRequest(
        semantics: .queryPost, body: body, timeoutInterval: Self.mediaMappingMatchTimeout, cachedRead: attempt
      ) { "/media/mapping/match" }
      guard self.session.credentialID == credential else { throw CancellationError() }
      let mapping = try self.decodeOptionalOrUnwrap(MediaMapping.self, from: data)
      if let mapping {
        return await self.recordMapping(
          mapping, for: query, forwardKey: forwardKey, serverKey: serverKey, cache: missCache, snapshot: snapshot)
      }
      if let confirmed = await self.mediaMappingStore.confirmedMapping(
        forwardKey: forwardKey, serverKey: serverKey)
      {
        return .mapping(confirmed)
      }
      return .miss
    }
    switch entry {
    case .mapping(let mapping): return mapping
    case .miss: return nil
    }
  }

  /// TMDB 详情页反查来源条目：只使用后端确认过、仍在有效期内的关系，并沿用共享识别门禁。
  func confirmedSource(
    source: String, tmdbType: String, tmdbID: Int, tmdbSeason: Int?
  ) async -> MediaMappingStore.ConfirmedSource? {
    guard supportsSharedMediaMapping else { return nil }
    return await mediaMappingStore.confirmedSource(
      source: source, tmdbType: tmdbType, tmdbID: tmdbID, tmdbSeason: tmdbSeason,
      serverKey: session.baseURL)
  }

  /// 与 Web 一致等 60s；超时后调用方改用名称识别。后端查找不随请求断开而停，
  /// 查到的关系写进 `MediaMappingStore`（30 天），没查到的结论短暂记住。
  private static let mediaMappingMatchTimeout: TimeInterval = 60

  /// 后端内置了到 TMDB 转换的来源（v3.2.9 `_PROJECTION_RULES`）。按需查找只发给它们；
  /// 预载的名称识别也只对它们做，插件等其他来源只在用户按下 TMDB 时识别。
  static let tmdbConvertibleSources: Set<String> = ["douban", "bangumi", "anilist"]
  /// 后端只接受纯数字 ID 的来源。
  private static let numericMediaMappingMatchSources: Set<String> = ["bangumi", "anilist"]

  private func mediaMappingMatchQuery(
    identity: MediaIdentity,
    type: String,
    season: Int?
  ) -> MediaMappingLookupQuery? {
    guard supportsMediaMappingMatch,
      let query = mediaMappingLookupQuery(identity: identity, type: type, season: season),
      Self.tmdbConvertibleSources.contains(query.source)
    else {
      return nil
    }
    if Self.numericMediaMappingMatchSources.contains(query.source),
      !query.mediaId.allSatisfy({ $0.isASCII && $0.isNumber })
    {
      return nil
    }
    return query
  }

  private struct MediaMappingLookupQuery {
    let source: String
    let mediaId: String
    let mediaType: String
    let season: Int?
  }

  private struct MediaMappingMatchBody: Encodable {
    let mediaSource: String
    let mediaId: String
    let type: String
    let season: Int?

    enum CodingKeys: String, CodingKey {
      case mediaSource = "media_source"
      case mediaId = "media_id"
      case type
      case season
    }
  }

  private func mediaMappingLookupQuery(
    identity: MediaIdentity,
    type: String,
    season: Int?
  ) -> MediaMappingLookupQuery? {
    guard let source = MediaIdentifier.normalizeSource(identity.source),
      source != "themoviedb"
    else {
      return nil
    }
    let mediaType = normalizeMediaType(type)
    guard mediaType == "movie" || mediaType == "tv" else { return nil }
    guard let mediaId = MediaIdentifier.normalizedString(identity.mediaId),
      mediaId != "0",
      mediaId.count <= 256
    else {
      return nil
    }

    // 电影不带季号；电视保留 0（特别季）并拒绝超出后端契约的负数/超大值。
    let querySeason = mediaType == "tv" ? season : nil
    if let querySeason, !(0...10000).contains(querySeason) { return nil }
    return MediaMappingLookupQuery(
      source: source, mediaId: mediaId, mediaType: mediaType, season: querySeason)
  }

  private func mediaMappingCacheKey(
    identity: MediaIdentity,
    type: String,
    season: Int?
  ) -> String {
    MediaMappingStore.forwardKey(
      source: identity.source, mediaID: identity.mediaId, mediaType: type, season: season)
  }

  /// 可选数据响应：`data: null` 表示未命中，`success: false` 仍按失败抛出。
  private func decodeOptionalOrUnwrap<T: Decodable>(
    _ type: T.Type,
    from data: Data
  ) throws -> T? {
    guard firstNonWhitespaceByte(in: data) == UInt8(ascii: "{") else {
      throw APIError.decodingError(
        DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: [],
            debugDescription: "Expected an object response for \(T.self)"
          )
        )
      )
    }
    let response = try JSONDecoder().decode(ApiResponse<T>.self, from: data)
    if response.success == false {
      throw APIError.serverMessage(response.localizedMessage ?? "Request failed")
    }
    if let wrappedData = response.data { return wrappedData }
    // 后端明确成功且 data 为空就是“没有关系”；不要把成功响应里的提示文案误判为失败。
    if response.success == true { return nil }
    if let message = response.localizedMessage, !message.isEmpty {
      throw APIError.invalidResponse(message)
    }
    return nil
  }

  /// 按片名、年份识别 TMDB 编号（规则见 `recognizeTmdbId`），结果在会话里记住（`libraryRecognitionCache`）：
  /// 认出存 7 天、认不出存 1 小时；请求失败不记，下次再识别。
  ///
  /// 缓存键包含参与识别的全部输入：片名、原名、年份、季号、归一化后的类型（「电视剧」和「tv」共用同一结论），
  /// 以及反向缓存里这个来源已经排除的条目——排除项变了就重新识别，不会继续给出已经证实认错的编号。
  /// 读反向缓存之前冻结会话：期间换了账号或服务器就放弃，不拿旧页面的输入用新会话发请求。
  func cachedRecognizedTmdbId(
    title: String,
    year: String?,
    type: String?,
    originalTitle: String? = nil,
    season: Int? = nil,
    origin: MediaRecognitionOrigin? = nil,
    refreshRecognition: Bool = false,
    retryMiss: Bool = false
  ) async throws -> Int? {
    // 空白的年份、类型和“没给”是一个意思：识别对 nil 不设限，对空串却会拒掉所有带年份的候选。
    // 先统一成 nil，缓存键和实际识别用同一份输入，nil 与空串不会共用一条错误的结论。
    guard let title = trimmedNonEmpty([title]) else { return nil }
    let year = trimmedNonEmpty([year])
    let type = trimmedNonEmpty([type])
    let originalTitle = trimmedNonEmpty([originalTitle])
    let snapshot = sessionSnapshot()
    let serverKey = session.baseURL
    let excluded = await rejectedRecognitionTargets(for: origin, serverKey: serverKey)
    try validateSessionSnapshot(snapshot)
    let excludedKey = excluded.map { "\($0.type)\($0.id)" }.sorted().joined(separator: ",")
    let key = [
      type.map { normalizeMediaType($0) } ?? "", year ?? "", season.map(String.init) ?? "", title,
      originalTitle ?? "", excludedKey,
    ]
    .map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0 }
    .joined(separator: "|")
    // 手动重查和到期复查跳过已完成的结果，仍与同名的在途识别共用请求。
    let recognized = try await sessionCachedValue(
      sessionScope.libraryRecognitionCache, key: key,
      acceptsCachedValue: { !refreshRecognition && (!retryMiss || $0 != nil) }
    ) {
      try await self.recognizeTmdbId(
        title: title, year: year, type: type, originalTitle: originalTitle, season: season,
        excluding: excluded)
    }
    // 识别期间这个来源可能刚被核对出认错（排除前发出、排除后才返回）：返回前按最新的排除记录再看一次，
    // 被排除了就带上新记录重新识别。所有按片名识别的入口都经过这里，各自不用再补检查。
    // 排除记录没变时结果已经按类型和编号排除过，直接用（来源没有类型时只能比编号，电影和剧集可能撞号）；
    // 记录只增不减，变了才重来，所以一定会停。
    guard let recognized, origin != nil else { return recognized }
    let kind = type.flatMap(MediaTitleMatching.mediaKind)
    let latest = await rejectedRecognitionTargets(for: origin, serverKey: serverKey)
    try validateSessionSnapshot(snapshot)
    guard latest != excluded,
      latest.contains(where: { $0.id == recognized && (kind == nil || $0.type == kind) })
    else {
      return recognized
    }
    return try await cachedRecognizedTmdbId(
      title: title, year: year, type: type, originalTitle: originalTitle, season: season, origin: origin,
      refreshRecognition: refreshRecognition, retryMiss: retryMiss)
  }

  /// 反向缓存里这个来源已经排除的 TMDB 条目；没有来源时为空。不给服务器键时按当前会话的服务器。
  func rejectedRecognitionTargets(
    for origin: MediaRecognitionOrigin?, serverKey: String? = nil
  ) async -> Set<TMDBRef> {
    guard let origin else { return [] }
    return await recognitionRejectionStore.rejectedTargets(
      for: origin, serverKey: serverKey ?? session.baseURL)
  }

  /// 名称识别跳过去后核对出认错了：记进反向缓存（用核对开始时冻结的服务器键），
  /// 再通知还拿着这个结果的预载任务和首页卡片丢掉它，下次按下时重新识别。
  func rejectNameRecognition(_ check: NameRecognitionCheck, serverKey: String) async {
    await recognitionRejectionStore.reject(check.target, for: check.origin, serverKey: serverKey)
    Logger.info(
      "[APIService] 名称识别认错，已记入反向缓存: \(check.origin.key) → \(check.target.type)/\(check.target.id)")
    NotificationCenter.default.post(
      name: .nameRecognitionRejected, object: self,
      userInfo: [NameRecognitionCheck.notificationUserInfoKey: check])
  }

  /// TMDB 条目的海报路径（读 MoviePilot 详情），只保留可用的图片路径，不把空壳详情当成长效缺图。
  func cachedTmdbPosterPath(tmdbID: Int, type: String?) async throws -> String? {
    try await cachedTmdbArtwork(tmdbID: tmdbID, type: type).posterPath
  }

  /// TMDB 条目的背景图路径（详情页顶部那张横图），与海报共用一次详情请求和会话缓存。
  func cachedTmdbBackdropPath(tmdbID: Int, type: String?) async throws -> String? {
    try await cachedTmdbArtwork(tmdbID: tmdbID, type: type).backdropPath
  }

  private func cachedTmdbArtwork(tmdbID: Int, type: String?) async throws -> TmdbArtwork {
    try await sessionCachedValue(sessionScope.tmdbArtworkCache, key: "\(type ?? "")|\(tmdbID)") {
      let media = MediaInfo(tmdb_id: tmdbID, source: "themoviedb", media_id: String(tmdbID), type: type)
      // 只要两个图片路径：详情页读过的详情直接用，没有时请求但整份详情不留在详情缓存里。
      let detail = try await self.fetchMediaDetail(media: media, storesInDetailCache: false)
      return TmdbArtwork(detail, id: tmdbID)
    }
  }

  /// 按片名识别 TMDB 编号，用于豆瓣 / Bangumi / AniList 来源和没有外部编号的媒体库条目。
  ///
  /// 1. TMDB 搜索：片名和原名各查一次（电视剧的「片名2」再用去掉季号的片名查一次），候选的标题、原名或别名
  ///    必须和已知片名一致（规则见 `MediaTitleMatching`），类型一致；年份规则见 `pickTMDBSearchCandidate`。
  ///    找到同年的候选就停；否则几次查询的候选合在一起再挑。
  /// 2. 搜索没有结果时回退到后端识别接口（适合带季、集、制作组信息的原始文件名）。后端会先把片名
  ///    重新解析一遍（例如把「99.9：…」解析成「99」），所以它给出的结果还要再核对：片名或别名必须对上，
  ///    年份不能明显对不上（见 `MediaTitleMatching.isImpossibleCandidate`）。
  /// `season` 是来源条目的季号（没给时从片名后缀解析）；`excluded` 里的条目（反向缓存记下的认错结果）两段都不接受。
  func recognizeTmdbId(
    title: String,
    year: String? = nil,
    type: String? = nil,
    originalTitle: String? = nil,
    season: Int? = nil,
    excluding excluded: Set<TMDBRef> = []
  ) async throws -> Int? {
    let snapshot = sessionSnapshot()
    let searchYear = year?.trimmingCharacters(in: .whitespaces)
    let normalizedTargetType = type.map { normalizeMediaType($0) }
    let isTV = normalizedTargetType == "tv"
    // 媒体库标题常带年份（Emby/Plex 的「片名 (2016)」），先剥掉年份：季号后缀在年份前面，
    // 「某剧 第二季 (2018)」剥掉年份才拆得出季号；再去掉季号后缀，才能对上 TMDB 的系列标题。
    let sourceSeason = MediaTitleMatching.sourceSeason(
      title: title, season: season, isTV: isTV, year: searchYear)
    let queryTitles = [title, originalTitle].compactMap {
      MediaTitleMatching.removingYear($0, year: searchYear)
    }.compactMap { text -> String? in
      let stripped = MediaTitleMatching.removingSeasonSuffix(text)
      return stripped.isEmpty ? nil : stripped
    }
    // 片名整个是季号（例如只有「第二季」）时没有可查的片名。
    guard let primaryQuery = queryTitles.first,
      MediaTitleMatching.normalized(primaryQuery) != nil
    else { return nil }
    let knownTitles = MediaTitleMatching.bases(queryTitles)
    // 豆瓣「片名2」式分季（只看电视剧）：再用去掉尾部季号的片名查、比对整剧，
    // 跳过去后由详情页按各季首播年核对。
    let numberedSeasonTitles =
      isTV ? queryTitles.compactMap(MediaTitleMatching.removingSeasonNumberSuffix) : []
    let numberedSeasonBases = MediaTitleMatching.bases(numberedSeasonTitles).subtracting(knownTitles)
    // 原名和片名归一化后一样时只查一次。
    var queries: [String] = []
    var seenQueries = Set<String>()
    for query in queryTitles + numberedSeasonTitles {
      guard let normalized = MediaTitleMatching.normalized(query),
        seenQueries.insert(normalized).inserted
      else { continue }
      queries.append(query)
    }
    // 第二季起豆瓣条目的年份是那一季的，常比整剧首播晚好几年：这时才接受首播更早的同名剧。
    let allowsEarlierPremiere = isTV && (sourceSeason ?? 0) >= 2
    func pick(_ candidates: [MediaInfo], exactYearOnly: Bool) -> TMDBSearchPick? {
      Self.pickTMDBSearchCandidate(
        candidates, knownTitles: knownTitles, numberedSeasonBases: numberedSeasonBases,
        targetType: normalizedTargetType, year: searchYear,
        allowsEarlierPremiere: allowsEarlierPremiere, exactYearOnly: exactYearOnly,
        excluded: excluded, normalizeType: normalizeMediaType)
    }

    // 搜索失败不直接返回：暂存错误并继续 fallback，fallback 也无结果时抛出，避免伪装 no-match。
    var firstStageError: Error?
    var candidates: [MediaInfo] = []
    var seenCandidates = Set<String>()
    for query in queries {
      do {
        Logger.debug(
          "[APIService] 开始 TMDB 搜索识别: '\(title)' -> 查询: '\(query)'",
          metadata: ["year": searchYear ?? "n/a", "type": type ?? "n/a"])
        // 不传 type，保持与 Web 搜索接口一致；显式锁定 TMDB，避免受后端默认识别源影响。
        let results = try await searchMedia(query: query, source: .themoviedb)
        guard isSessionUnchanged(from: snapshot) else { throw CancellationError() }
        for result in results {
          let key = "\(MediaTitleMatching.mediaKind(result.type) ?? "")|\(result.tmdb_id.map(String.init) ?? "")"
          if seenCandidates.insert(key).inserted { candidates.append(result) }
        }
        if let found = pick(candidates, exactYearOnly: true) {
          Logger.info("[APIService] Search 识别成功（\(found.rule)）: '\(query)' → \(found.title ?? ""), TMDB: \(found.id)")
          return found.id
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        firstStageError = firstStageError ?? error
        Logger.error("[APIService] searchMedia during recognition failed: \(error)")
      }
    }
    if let found = pick(candidates, exactYearOnly: false) {
      Logger.info("[APIService] Search 识别成功（\(found.rule)）: '\(title)' → \(found.title ?? ""), TMDB: \(found.id)")
      return found.id
    }

    // 回退到后端识别接口：适用于包含季、集、制作组信息的原始文件名字符串。
    guard isSessionUnchanged(from: snapshot) else { throw CancellationError() }
    do {
      Logger.debug("[APIService] Search 未命中，尝试 Fallback 到后端 Recognize 接口: \(title)")
      let recognizeQuery =
        (searchYear != nil && !title.contains(searchYear!)) ? "\(title) \(searchYear!)" : title
      let result = try await recognizeMedia(title: recognizeQuery, source: .themoviedb)
      guard isSessionUnchanged(from: snapshot) else { throw CancellationError() }

      if let info = result.media_info,
        let tmdbId = MediaIdentifier.validNumericIdentifier(info.tmdb_id)
      {
        // 识别出的类型不符、片名对不上、年份明显对不上或已被反向缓存排除，都按「不是这部」拒绝。
        //
        // 但「拒绝这个结果」不等于「媒体不存在」—— 只有首段**查完过**才谈得上无匹配。
        // 首段失败（超时/500）时这里的 nil 会被 `getTMDBJumpTarget` 当成「媒体不存在」，
        // 弹出误导性的「未识别到此媒体的TMDB信息」，故首段失败过就抛出它的原始错误。
        // 只对明确是第 1 季的来源收紧首播年；没写季号的保持宽松：没写季号的后续季（Bangumi「第二期」等）
        // 靠这里才认得出，认错的由跳转后的年份核对排除。
        if let reason = Self.recognizedCandidateRejection(
          info, tmdbId: tmdbId, knownTitles: knownTitles.union(numberedSeasonBases),
          targetType: normalizedTargetType,
          year: searchYear, isFirstSeason: isTV && sourceSeason == 1,
          excluded: excluded, normalizeType: normalizeMediaType)
        {
          Logger.warning("[APIService] 拒绝后端识别结果 \(info.title ?? "")（TMDB \(tmdbId)）：\(reason)")
          if let firstStageError { throw firstStageError }
          return nil
        }
        Logger.info("[APIService] Recognize 识别成功: \(info.title ?? ""), TMDB: \(tmdbId)")
        return tmdbId
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      Logger.error("[APIService] recognizeMedia fallback failed: \(error)")
      // 两段都失败时抛出首段原始错误（若首段未失败则抛尾段错误），
      // 让调用方区分"识别失败"与"真正无匹配"。
      throw firstStageError ?? error
    }

    // 兜底请求本身成功、却没给出可用 ID。若首段曾失败，此刻手上只有「一次不完整的查询」，
    // 不能据此断言「媒体不存在」—— 抛出首段原始错误，让调用方按识别失败处理。
    if let firstStageError {
      throw firstStageError
    }

    Logger.info("[APIService] 识别失败: \(title)")
    return nil
  }

  /// 搜索阶段选中的候选，连同命中的是哪一档规则（写进日志，便于排查认错）。
  nonisolated struct TMDBSearchPick: Equatable, Sendable {
    let id: Int
    let title: String?
    let rule: String
  }

  /// 从 TMDB 搜索结果里挑：片名（标题、原名、别名）与已知片名一致、类型一致、没被排除。
  ///
  /// 年份按档挑，同一档按搜索顺序取第一个：年份相同 > 相差一年 > 候选没写年份
  /// （已播出的作品 TMDB 基本有日期，没写年份的多是未定档的同名新作，跳过去也核对不了）>
  /// （`allowsEarlierPremiere` 时）首播更早的电视剧、取年份最近的——豆瓣第二季起的条目年份是那一季的，
  /// 跳过去后由详情页按各季首播年核对。`exactYearOnly` 时只看第一档，用来决定能不能提前结束查询。
  /// 来源没有年份时直接取第一个。`numberedSeasonBases` 是「片名2」式分季去掉尾部季号的片名，只拿来比对电视剧。
  /// 同名同年的几个候选按搜索顺序取第一个：年份分不出它们，跳转后的核对也一样分不出。
  /// 候选年份只读 `year`：MoviePilot 的搜索结果总按首播或上映日期填好年份。
  nonisolated static func pickTMDBSearchCandidate(
    _ results: [MediaInfo],
    knownTitles: Set<String>,
    numberedSeasonBases: Set<String> = [],
    targetType: String?,
    year: String?,
    allowsEarlierPremiere: Bool = false,
    exactYearOnly: Bool = false,
    excluded: Set<TMDBRef>,
    normalizeType: (String) -> String
  ) -> TMDBSearchPick? {
    let wantedYear = MediaTitleMatching.year(year)
    let matched = results.compactMap { result -> (pick: (Int, String?), year: Int?, isTV: Bool)? in
      guard let tmdbId = MediaIdentifier.validNumericIdentifier(result.tmdb_id) else { return nil }
      if let targetType, let resultType = result.type, targetType != normalizeType(resultType) {
        return nil
      }
      let kind = MediaTitleMatching.mediaKind(result.type) ?? targetType
      if let kind, excluded.contains(TMDBRef(type: kind, id: tmdbId)) { return nil }
      let names = MediaTitleMatching.bases(
        [result.title, result.original_title, result.original_name] + (result.names ?? []).map { $0 as String? })
      let isTV = kind == "tv"
      guard !knownTitles.isDisjoint(with: names)
        || (isTV && !numberedSeasonBases.isDisjoint(with: names))
      else { return nil }
      return ((tmdbId, result.title), MediaTitleMatching.year(result.year), isTV)
    }
    func make(_ candidate: (pick: (Int, String?), year: Int?, isTV: Bool)?, _ rule: String) -> TMDBSearchPick? {
      candidate.map { TMDBSearchPick(id: $0.pick.0, title: $0.pick.1, rule: rule) }
    }
    guard let wantedYear else { return make(matched.first, "来源无年份") }
    if let exact = make(matched.first { $0.year == wantedYear }, "同年") { return exact }
    guard !exactYearOnly else { return nil }
    if let near = make(
      matched.first { $0.year.map { abs($0 - wantedYear) <= MediaTitleMatching.yearTolerance } == true },
      "相差一年")
    {
      return near
    }
    if let undated = make(matched.first { $0.year == nil }, "候选无年份") { return undated }
    guard allowsEarlierPremiere else { return nil }
    let earlier = matched.filter { $0.isTV && ($0.year ?? .max) < wantedYear }
    return make(earlier.max { ($0.year ?? 0) < ($1.year ?? 0) }, "首播更早")
  }

  /// 后端识别结果为什么不能用；能用时为 nil。
  nonisolated static func recognizedCandidateRejection(
    _ info: MediaInfo,
    tmdbId: Int,
    knownTitles: Set<String>,
    targetType: String?,
    year: String?,
    isFirstSeason: Bool = false,
    excluded: Set<TMDBRef>,
    normalizeType: (String) -> String
  ) -> String? {
    if let targetType, let recognizedType = info.type, targetType != normalizeType(recognizedType) {
      return "类型不符（期望 \(targetType)，实际 \(recognizedType)）"
    }
    let kind = MediaTitleMatching.mediaKind(info.type) ?? targetType
    if let kind, excluded.contains(TMDBRef(type: kind, id: tmdbId)) {
      return "已被反向缓存排除"
    }
    let names = MediaTitleMatching.bases(
      [info.title, info.original_title, info.original_name] + (info.names ?? []).map { $0 as String? })
    if knownTitles.isDisjoint(with: names) {
      return "片名和别名都对不上"
    }
    let candidateYear = MediaTitleMatching.year(info.year) ?? MediaTitleMatching.year(info.release_date)
    if MediaTitleMatching.isImpossibleCandidate(
      originYear: MediaTitleMatching.year(year), candidateYear: candidateYear, isTV: kind == "tv",
      isFirstSeason: isFirstSeason)
    {
      return "年份对不上（来源 \(year ?? "")，候选 \(candidateYear.map(String.init) ?? "")）"
    }
    return nil
  }

  /// 宿主内置与启用插件注册的媒体来源目录，与 Web `useMediaSources` 同源。
  /// v2 没有这个接口，直接返回空数组，调用方保留内置来源，避免每次都发一个必然失败的请求。
  func fetchMediaSources() async throws -> [MediaSourceInfo] {
    guard backendEndpoints.supportsMediaSourceCatalog else { return [] }
    return try await sessionCachedValue(sessionScope.mediaSourceCatalogCache, key: "sources") {
      [weak self] in
      guard let self else { throw CancellationError() }
      guard self.backendEndpoints.supportsMediaSourceCatalog else { return [] }
      let data = try await self.bearerRequest {
        guard self.backendEndpoints.supportsMediaSourceCatalog else { throw CancellationError() }
        return "/media/source"
      }
      return try await self.decodeOrUnwrap([MediaSourceInfo].self, from: data)
    }
  }

  /// 手动写入表单的媒体 ID 选择器，与 Web MediaIdSelector 请求保持一致。
  func searchManualMedia(
    title: String,
    source: MediaSearchSource
  ) async throws -> [MediaInfo] {
    let data = try await bearerRequest {
      try buildEndpoint(
        path: "/media/search",
        params: [
          "title": title,
          "page": "1",
          "count": "20",
          backendEndpoints.mediaSourceQueryKey: source.rawValue,
        ])
    }
    return try await decodeOrUnwrap([MediaInfo].self, from: data)
  }

  /// 搜索合集
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SearchBarDialog.vue (searchMedia('collection'))
  /// - 应用场景: 聚合搜索页面的“合集”分类。用户在搜索框输入关键词并选择“合集”时调用，用于搜索 TMDB 系列电影。
  func searchCollection(
    query: String,
    page: Int = 1,
    source: MediaSearchSource? = nil
  ) async throws -> [MediaInfo] {
    let data = try await bearerRequest {
      try buildEndpoint(path: "/media/search", params: [
        "type": "collection", "title": query, "page": String(page),
        backendEndpoints.mediaSourceQueryKey: source?.rawValue,
      ])
    }
    return try await decodeOrUnwrap([MediaInfo].self, from: data)
  }

  /// 搜索人物
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SearchBarDialog.vue (searchMedia('person'))
  /// - 应用场景: 聚合搜索页面的“演职员”分类。用户在搜索框输入关键词并选择“人物”时调用，用于搜索导演、演员等资料。
  func searchPerson(
    query: String,
    page: Int = 1,
    source: MediaSearchSource? = nil
  ) async throws -> [Person] {
    let data = try await bearerRequest {
      try buildEndpoint(path: "/media/search", params: [
        "type": "person", "title": query, "page": String(page),
        backendEndpoints.mediaSourceQueryKey: source?.rawValue,
      ])
    }
    return try await decodeOrUnwrap([Person].self, from: data)
  }

  /// 只复用详情页已知的推荐和相似列表，路径段数不同的自定义来源不套用详情有效期。
  private static func isRelatedMediaEndpoint(_ endpoint: String) -> Bool {
    let path = endpoint.prefix { $0 != "?" }.split(separator: "/")
    guard path.count >= 3 else { return false }
    switch (path[0], path[1], path.count) {
    case ("tmdb", "recommend", 4), ("tmdb", "similar", 4), ("douban", "recommend", 4),
      ("bangumi", "recommend", 3), ("anilist", "recommend", 3):
      return true
    default: return false
    }
  }

  /// 通用推荐/发现列表获取接口（底层支撑）
  /// - 对应前端:
  ///   1. MoviePilot-Frontend/src/pages/recommend.vue (apipath: recommend/* 系列)
  ///   2. MoviePilot-Frontend/src/views/discover/TheMovieDbView.vue (apipath: discover/tmdb_*)
  ///   3. MoviePilot-Frontend/src/views/discover/DoubanView.vue (apipath: discover/douban_*)
  ///   4. MoviePilot-Frontend/src/views/discover/BangumiView.vue (apipath: discover/bangumi)
  ///   5. MoviePilot-Frontend/src/components/workflow/FetchMediasAction.vue (apipath: recommend/*)
  /// - 应用场景:
  ///   1. 推荐页面 (RecommendViewModel)：加载流行、热门、榜单等货架。
  ///   2. 发现页面 (ExploreViewModel)：按数据源分类加载列表。
  ///   3. 详情页面逻辑支撑：作为 fetchMediaRecommendations 和 fetchMediaSimilar 的底层实现，详情页不能直接调用。
  func fetchRecommend(path: String, page: Int = 1, forceRefresh: Bool = false) async throws -> [MediaInfo] {
    let endpoint = try relativeBackendEndpoint(path: path, params: ["page": String(page)])
    guard accessPolicy.canReadRecommendation(path: endpoint) else { throw CancellationError() }
    // 自定义、随机和实时来源保留原读取方式。用实际请求路径区分来源、类型、筛选和分页。
    let cache: CoalescingCache<String, [MediaInfo]>?
    if page == 1, Self.isRelatedMediaEndpoint(endpoint) {
      cache = sessionScope.reads.related
    } else if page == 1, RecommendViewModel.allShelves.contains(where: { $0.id == path }) {
      cache = sessionScope.reads.shelves
    } else {
      cache = nil
    }
    let load: @MainActor @Sendable () async throws -> [MediaInfo] = {
      let data = try await self.bearerRequest(semantics: cache != nil || forceRefresh ? .freshRead : .read) {
        guard self.accessPolicy.canReadRecommendation(path: endpoint) else { throw CancellationError() }
        return endpoint
      }
      return try await self.decodeOrUnwrap([MediaInfo].self, from: data)
    }
    let items: [MediaInfo]
    if let cache {
      // Top Shelf 与页面共享首屏。强刷失败或查空时，下次普通读取必须重新请求。
      if forceRefresh { cache.removeCachedValue(forKey: endpoint) }
      items = try await sessionCachedValue(cache, key: endpoint, forceRefresh: forceRefresh, load: load)
    } else {
      items = try await load()
    }
    guard accessPolicy.canReadRecommendation(path: endpoint) else { throw CancellationError() }
    return items
  }

  private func readPage<T: Decodable & Sendable>(
    _ cache: CoalescingCache<String, T>, endpoint: String, first: Bool = true,
    forceRefresh: Bool = false, preserveRecoveryFailure: Bool = false
  ) async throws -> T {
    let load: @MainActor @Sendable () async throws -> T = {
      let data = try await self.bearerRequest(preserveRecoveryFailure: preserveRecoveryFailure) { endpoint }
      return try await self.decodeOrUnwrap(T.self, from: data)
    }
    guard first else { return try await load() }
    if forceRefresh { cache.removeCachedValue(forKey: endpoint) }
    return try await sessionCachedValue(cache, key: endpoint, forceRefresh: forceRefresh, load: load)
  }

  func fetchDiscoverSources(forceRefresh: Bool = false) async throws -> [DiscoverSourceDescriptor] {
    try await readPage(sessionScope.reads.discovery, endpoint: "/discover/source", forceRefresh: forceRefresh)
  }

  func fetchRecommendSources(forceRefresh: Bool = false) async throws -> [RecommendSourceDescriptor] {
    try await readPage(sessionScope.reads.recommendations, endpoint: "/recommend/source", forceRefresh: forceRefresh)
  }

  /// 获取订阅分享列表
  /// - 对应前端: MoviePilot-Frontend/src/views/subscribe/SubscribeShareView.vue (fetchData)
  /// - 应用场景: "探索"页面的"订阅分享"板块，分页加载用户分享的订阅规则。
  func fetchSubscriptionShares(path: String, page: Int = 1) async throws -> [SubscribeShare] {
    let absolutePath = path.hasPrefix("/") ? path : "/\(path)"
    let endpoint = try buildEndpoint(
      path: absolutePath,
      params: [
        "page": String(page),
        "count": "30",
      ]
    )
    let data = try await bearerRequest(endpoint: endpoint)
    return try await decodeOrUnwrap([SubscribeShare].self, from: data)
  }

  /// 搜索订阅分享
  /// - 对应前端: MoviePilot-Frontend/src/views/subscribe/SubscribeShareView.vue (但增加了搜索功能)
  /// - 应用场景: 聚合搜索页面，与电影、电视剧、人物等结果一同展示。
  func searchSubscriptionShares(query: String, page: Int = 1) async throws -> [SubscribeShare] {
    let endpoint = try buildEndpoint(
      path: "/subscribe/shares",
      params: [
        "name": query,
        "page": String(page),
        "count": "20",
      ])
    let data = try await bearerRequest(endpoint: endpoint)
    return try await decodeOrUnwrap([SubscribeShare].self, from: data)
  }

  /// 获取推荐媒体
  /// - 对应前端: MoviePilot-Frontend/src/views/discover/MediaDetailView.vue (按 TMDB、豆瓣、Bangumi、AniList 字段顺序构造 recommend 路径)
  /// - 应用场景: 在媒体详情页底部，根据 Web 支持的辅助内容来源获取“推荐”列表。
  /// - ⚠️ 注意: Bangumi 的推荐接口不需要传 type。
  func fetchMediaRecommendations(detail: MediaInfo, page: Int = 1) async throws -> [MediaInfo] {
    guard let identity = detail.auxiliaryContentIdentity else { return [] }
    // Bangumi / AniList 的路径与是否带类型无关，抽成按来源身份调用的函数，
    // 详情页的来源推荐行也走它，避免两处各拼一次。
    if identity.source == "bangumi" || identity.source == "anilist" {
      return try await fetchSourceRecommendations(
        source: identity.source, mediaID: identity.mediaId, page: page)
    }
    var path: String?
    if identity.source == "themoviedb" {
      guard let type = detail.type?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
      else { return [] }
      path = "tmdb/recommend/\(identity.mediaId)/\(type)"
    } else if identity.source == "douban" {
      // 豆瓣 ID 只接受纯数字、类型按单段编码：与 `fetchDoubanRecommendations` 共用同一份路径规则，
      // 避免 `relativeBackendEndpoint` 重建 path 时把 `%2F` 还原成多段。
      guard let doubanPath = Self.doubanRecommendPath(
        doubanID: identity.mediaId, typeName: detail.type ?? "")
      else { return [] }
      path = doubanPath
    }

    guard let finalPath = path else { return [] }
    return try await fetchRecommend(path: finalPath, page: page)
  }

  /// 按来源身份取推荐：Bangumi / AniList 的推荐接口只有媒体 ID，没有类型段。
  /// 详情页从来源卡片进来时用它加载对应推荐行。
  func fetchSourceRecommendations(
    source: String,
    mediaID: String,
    page: Int = 1
  ) async throws -> [MediaInfo] {
    guard let path = Self.sourceRecommendationPath(source: source, mediaID: mediaID) else {
      return []
    }
    return try await fetchRecommend(path: path, page: page)
  }

  /// Bangumi / AniList 推荐路径。后端要求纯数字 ID；含分隔符的 ID 直接拒绝，
  /// 避免 URLComponents 重建路径时把 %2F 还原成多段。
  static func sourceRecommendationPath(source: String, mediaID: String) -> String? {
    guard let source = MediaIdentifier.normalizeSource(source),
      source == "bangumi" || source == "anilist",
      let mediaID = MediaIdentifier.positiveNumericSourceIdentifier(mediaID),
      let encodedID = encodeMediaIDPathSegment(mediaID)
    else { return nil }
    return "\(source)/recommend/\(encodedID)"
  }

  /// 豆瓣推荐：按豆瓣条目 ID 取「喜欢这个的人也喜欢」。
  ///
  /// 与详情的主来源无关：TMDB 详情页本身没有豆瓣 ID，靠解析（详情自带 / IMDb 直查 / 名称识别）
  /// 拿到条目后再调它。与 Web `MediaCardSlideView` 的 `douban/recommend/{doubanid}/{type}` 一致。
  func fetchDoubanRecommendations(
    doubanID: String,
    typeName: String,
    page: Int = 1
  ) async throws -> [MediaInfo] {
    guard let path = Self.doubanRecommendPath(doubanID: doubanID, typeName: typeName) else {
      return []
    }
    return try await fetchRecommend(path: path, page: page)
  }

  /// 豆瓣推荐路径：`douban/recommend/{id}/{type}`。豆瓣条目 ID 是纯数字，含分隔符的 ID
  /// 直接拒绝，避免经 `relativeBackendEndpoint` 重建 path 时把 `%2F` 还原成真实 `/`
  /// （同 `sourceRecommendationPath`）。`fetchMediaRecommendations` 的豆瓣分支与
  /// `fetchDoubanRecommendations` 共用，防止两处规则漂移。
  /// 后端会回 `"0"` 表示没有豆瓣编号，和其他豆瓣入口一样按没有处理。
  static func doubanRecommendPath(doubanID: String, typeName: String) -> String? {
    let typeName = typeName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !typeName.contains("/"),
      let normalizedID = DoubanDiscussionAvailability.normalizedDoubanID(doubanID),
      normalizedID.allSatisfy({ $0.isASCII && $0.isNumber }),
      let encodedID = encodeMediaIDPathSegment(normalizedID),
      let encodedType = encodeMediaIDPathSegment(typeName),
      !encodedType.isEmpty
    else { return nil }
    return "douban/recommend/\(encodedID)/\(encodedType)"
  }

  /// 获取类似媒体
  /// - 对应前端: MoviePilot-Frontend/src/views/discover/MediaDetailView.vue (构造 tmdb/similar/* 系列路径)
  /// - 应用场景: 媒体详情页获取相似推荐内容。
  /// - ⚠️ 注意: Web 只要详情包含有效 TMDB ID 就显示相似内容，不要求主身份为 TMDB。
  func fetchMediaSimilar(detail: MediaInfo, page: Int = 1) async throws -> [MediaInfo] {
    guard let identity = detail.auxiliaryContentIdentity, identity.source == "themoviedb" else {
      return []
    }
    guard let type = detail.type?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
    else { return [] }
    let path = "tmdb/similar/\(identity.mediaId)/\(type)"
    return try await fetchRecommend(path: path, page: page)
  }

  /// 获取合集信息
  /// - 对应前端: MoviePilot-Frontend/src/components/cards/MediaCard.vue (触发跳转), MoviePilot-Frontend/src/views/discover/MediaCardListView.vue (分页加载)
  /// - 应用场景: 用户点击合集卡片后，在合集详情页分页浏览影片列表。
  func fetchCollection(collectionId: Int, page: Int, title: String) async throws -> [MediaInfo] {
    let endpoint = try buildEndpoint(
      path: "/tmdb/collection/\(collectionId)",
      params: [
        "page": String(page),
        "title": title,
      ])
    return try await readPage(sessionScope.reads.works, endpoint: endpoint, first: page == 1, preserveRecoveryFailure: true)
  }

  /// 获取下载客户端列表
  /// - 对应前端: MoviePilot-Frontend/src/pages/downloading.vue, src/components/dialog/SiteAddEditDialog.vue, src/components/dialog/AddDownloadDialog.vue, src/components/dialog/SubscribeEditDialog.vue
  /// - 应用场景: 获取系统配置的所有下载器实例，用于切换下载器视图或在站点/订阅配置中选择下载目标
  func fetchDownloadClients() async throws -> [DownloaderConf] {
    let data = try await bearerRequest(endpoint: "/download/clients")
    return try await decodeOrUnwrap([DownloaderConf].self, from: data)
  }

  func fetchDownloadClientsOptions() async throws -> [DownloaderConf] {
    return try await sessionCachedValue(sessionScope.reads.clients, key: "clients") {
      try await self.fetchDownloadClients()
    }
  }

  func cachedEpisodeTrialDownloadClients(allowExpired: Bool = false) -> [DownloaderConf]? {
    episodeTrialDownloadClientsCache.cachedValue(for: "clients", allowExpired: allowExpired)
  }

  /// 查找已有下载时强制刷新。估算用的后台刷新没有数据时直接降级。
  func fetchEpisodeTrialDownloadClients(forceRefresh: Bool = false) async throws -> [DownloaderConf] {
    try await sessionCachedValue(
      episodeTrialDownloadClientsCache, key: "clients", forceRefresh: forceRefresh
    ) { [weak self] in
      guard let self else { throw CancellationError() }
      if forceRefresh { return try await self.fetchDownloadClients() }

      // 后台补类型只影响 ETA，认证挑战交给正常的试看请求处理。
      let data = try await self.performRequest(
        endpoint: "/download/clients", semantics: .read, body: nil, timeoutInterval: 5,
        lease: self.currentLease(), requireCurrentLease: true).bodyWithoutRecovery()
      return try await self.decodeOrUnwrap([DownloaderConf].self, from: data)
    }
  }

  /// 获取下载中任务
  /// - 对应前端: MoviePilot-Frontend/src/views/reorganize/DownloadingListView.vue (通过 apipath)
  /// - 应用场景: 获取特定下载器当前的下载任务列表
  func fetchDownloading(clientName: String) async throws -> [DownloadingInfo] {
    let endpoint = try buildEndpoint(path: "/download/", params: ["name": clientName])
    let data = try await bearerRequest(endpoint: endpoint)
    let snapshots = try await decodeListResponse([DownloadingInfo.Snapshot].self, from: data)
    return snapshots.map(DownloadingInfo.init(snapshot:))
  }

  static let episodeTrialHistoryPageSize = 100

  /// 下载历史按下载时间倒序，一页 `episodeTrialHistoryPageSize` 条。
  func fetchEpisodeTrialDownloadHistory(page: Int = 1) async throws -> [EpisodeTrialHistoryRecord] {
    let endpoint = try buildEndpoint(
      path: "/history/download", params: ["page": String(page), "count": String(Self.episodeTrialHistoryPageSize)])
    let data = try await bearerRequest(endpoint: endpoint)
    return try await decodeOrUnwrap([EpisodeTrialHistoryRecord].self, from: data)
  }

  /// 试看按下载 hash 找整理记录：只解码试看用到的字段，和整理历史页各自按自己的记录类型解码，
  /// 一方需要的字段缺失不会让另一方整批失败。
  func fetchEpisodeTrialTransferHistory(title: String?, page: Int) async throws
    -> (records: [EpisodeTrialHistoryRecord], total: Int?)
  {
    struct Page: Decodable {
      let list: [EpisodeTrialHistoryRecord]
      let total: Int?
    }
    let result = try await transferHistoryPage(Page.self, page: page, count: Self.episodeTrialHistoryPageSize, title: title)
    return (result.list, result.total)
  }

  func fetchEpisodeTrialTransferQueue() async throws -> [EpisodeTrialTransferJob] {
    let data = try await bearerRequest(endpoint: "/transfer/queue")
    return try await decodeOrUnwrap([EpisodeTrialTransferJob].self, from: data)
  }

  /// 仅这组沿用空响应成功约定的下载操作，允许零字节回执更新认证时间。
  private func downloadAction(endpoint: String, method: String) async throws -> (success: Bool, message: String?) {
    let data = try await bearerRequest(semantics: .mutation(method: method), acceptsEmptyAction: true) { endpoint }
    return try decodeActionResponseSync(from: data)
  }

  /// 马上运行 MoviePilot 的「下载文件整理」服务（平时每 5 分钟一次），仅管理员。
  /// - 对应前端: MoviePilot-Frontend/src/views/system/ServiceView.vue（服务列表里的执行按钮）
  /// - MoviePilot 扫一遍下载器、把下完还没整理的任务放进整理队列才回复，整理在后台进行；
  ///   这个服务正在运行时这次跳过，照样回复成功。
  func runDownloadTransfer() async throws -> (success: Bool, message: String?) {
    let endpoint = try buildEndpoint(path: "/system/runscheduler", params: ["jobid": "transfer"])
    return try await downloadAction(endpoint: endpoint, method: "GET")
  }

  /// 暂停下载任务
  /// - 对应前端: MoviePilot-Frontend/src/components/cards/DownloadingCard.vue (toggleDownload)
  /// - 应用场景: 在下载任务列表页暂停指定的下载任务。
  func stopDownload(clientName: String, hash: String) async throws -> (
    success: Bool, message: String?
  ) {
    let endpoint = try buildEndpoint(path: "/download/stop/\(hash)", params: ["name": clientName])
    return try await downloadAction(endpoint: endpoint, method: "GET")
  }

  /// 继续下载任务
  /// - 对应前端: MoviePilot-Frontend/src/components/cards/DownloadingCard.vue (toggleDownload)
  /// - 应用场景: 在下载任务列表页恢复指定的已暂停任务。
  func startDownload(clientName: String, hash: String) async throws -> (
    success: Bool, message: String?
  ) {
    let endpoint = try buildEndpoint(path: "/download/start/\(hash)", params: ["name": clientName])
    return try await downloadAction(endpoint: endpoint, method: "GET")
  }

  /// 删除下载任务
  /// - 对应前端: MoviePilot-Frontend/src/components/cards/DownloadingCard.vue (deleteDownload)
  /// - 应用场景: 在下载任务列表页删除指定的任务。
  func deleteDownload(clientName: String, hash: String) async throws -> (
    success: Bool, message: String?
  ) {
    let endpoint = try buildEndpoint(
      path: "/download/\(hash)",
      params: ["name": clientName]
    )
    return try await downloadAction(endpoint: endpoint, method: "DELETE")
  }

  // MARK: - Transfer History

  /// 获取媒体整理历史
  /// - 对应前端: `MoviePilot-Frontend/src/views/reorganize/TransferHistoryView.vue`
  /// - 应用场景: "媒体整理"页面，分页加载历史记录。
  /// - Parameters:
  ///   - page: 分页页码。
  ///   - count: 每页数量。
  ///   - title: 按标题搜索的关键词。
  ///   - status: 成功或失败，未指定时返回所有状态。
  func fetchTransferHistory(page: Int, count: Int, title: String?, status: Bool? = nil) async throws
    -> TransferHistoryResponse
  {
    try await transferHistoryPage(TransferHistoryResponse.self, page: page, count: count, title: title, status: status)
  }

  /// 单集对应按剧名查这部剧的整理记录（`title` 同时匹配标题、源路径和目标路径），只要成功的一页。
  /// 只解码对应用到的字段，和整理历史页、试看各自按自己的记录类型解码。
  func fetchEpisodeMatchTransferRecords(title: String, page: Int, count: Int) async throws
    -> (records: [EpisodeTransferRecord], total: Int?)
  {
    struct Page: Decodable {
      let list: [EpisodeTransferRecord]
      let total: Int?
    }
    let result = try await transferHistoryPage(Page.self, page: page, count: count, title: title, status: true)
    return (result.list, result.total)
  }

  /// 整理历史的一页，按调用方给的类型解码。`status` 为 nil 时成功和失败的都要。
  func transferHistoryPage<Page: Decodable>(
    _ type: Page.Type, page: Int, count: Int, title: String?, status: Bool? = nil
  ) async throws -> Page {
    let endpoint = try buildEndpoint(
      path: "/history/transfer",
      params: [
        "page": String(page),
        "count": String(count),
        "title": title,
        "status": status.map { $0 ? "true" : "false" },
      ])
    let data = try await bearerRequest(endpoint: endpoint)
    return try await decodeOrUnwrap(type, from: data)
  }

  /// 删除整理历史记录
  /// - 对应前端: `MoviePilot-Frontend/src/views/reorganize/TransferHistoryView.vue` (remove)
  /// - 应用场景: 在"媒体整理"页面删除一条或多条历史记录。
  /// - Parameters:
  ///   - item: 要删除的历史记录项。
  ///   - deleteSource: 是否同时删除源文件。
  ///   - deleteDest: 是否同时删除目标文件。
  func deleteTransferHistory(
    item: TransferHistory,
    deleteSource: Bool,
    deleteDest: Bool
  )
    async throws
    -> (success: Bool, message: String?)
  {
    let body = try JSONEncoder().encode(item)
    let endpoint = try buildEndpoint(
      path: "/history/transfer",
      params: [
        "deletesrc": String(deleteSource),
        "deletedest": String(deleteDest),
      ])
    let snapshot = sessionSnapshot()
    do {
      let data = try await bearerRequest(endpoint: endpoint, semantics: .mutation(method: "DELETE"), body: body)
      let response = try JSONDecoder().decode(ActionResponse.self, from: data)
      if response.success != false, deleteSource || deleteDest { invalidateTransferReads(from: snapshot) }
      return (response.success ?? false, response.localizedMessage)
    } catch where APIError.WriteFailure(error) == .unknown {
      if deleteSource || deleteDest { invalidateTransferReads(from: snapshot) }
      throw error
    }
  }

  private func invalidateTransferReads(
    from snapshot: APIServiceSessionSnapshot, pending: ReorganizeForm? = nil, previous: TransferHistory? = nil
  ) {
    guard isSessionUnchanged(from: snapshot), backgroundLogin == nil else { return }
    // 可能先提交整理，之后才首次进入媒体库。待核实范围也要随当前账号保留。
    if let pending { sessionScope.playbackCoordinator.notePendingTransfer(pending, previous: previous) }
    activeSessionScope?.libraryContentChanged(.files)
  }

  /// 单条 AI 重新整理历史记录
  /// - 对应前端: `MoviePilot-Frontend/src/views/reorganize/TransferHistoryView.vue`
  func aiRedoTransferHistory(id: Int) async throws -> (progressKey: String, acceptedIds: [Int]) {
    try await submitAiRedo(path: "/history/transfer/\(id)/ai-redo", ids: [id], body: nil)
  }

  /// 批量 AI 重新整理历史记录
  /// - 对应前端: `MoviePilot-Frontend/src/views/reorganize/TransferHistoryView.vue`
  func aiRedoTransferHistories(ids: [Int]) async throws -> (
    progressKey: String, acceptedIds: [Int]
  ) {
    try await submitAiRedo(
      path: "/history/transfer/ai-redo", ids: ids, body: JSONEncoder().encode(["history_ids": ids]))
  }

  private func submitAiRedo(
    path: String, ids: [Int], body: Data?
  ) async throws -> (progressKey: String, acceptedIds: [Int]) {
    let data = try await bearerRequest(semantics: .mutation(method: "POST"), body: body) {
      guard self.backendEdition != .lite else {
        throw APIError.requestRejected("MoviePilot Lite 不支持 AI 重新整理")
      }
      return try self.buildEndpoint(path: path)
    }
    return try decodeAiRedoResponse(data, fallbackIds: ids)
  }

  private func decodeAiRedoResponse(_ data: Data, fallbackIds: [Int]) throws -> (
    progressKey: String, acceptedIds: [Int]
  ) {
    struct AiRedoResponse: Codable {
      let success: Bool?
      let message: String?
      let message_i18n: String?
      let data: AiRedoResponseData?
    }
    struct AiRedoResponseData: Codable {
      let progress_key: String?
      let history_ids: [Int]?
    }
    let res = try JSONDecoder().decode(AiRedoResponse.self, from: data)
    let message = trimmedNonEmpty([res.message_i18n, res.message])
    try requireSuccess(res.success, message: message ?? "未知错误")
    guard let key = res.data?.progress_key, !key.isEmpty else {
      throw APIError.invalidResponse(message ?? "AI 整理失败")
    }
    return (progressKey: key, acceptedIds: res.data?.history_ids ?? fallbackIds)
  }

  func matchTransferTarget(_ query: TransferTargetQuery) async throws -> MatchedTransferTarget? {
    guard accessPolicy.canMatchHistoryTarget else { return nil }
    let body = try await bearerRequest(endpoint: "/transfer/manual/target-path", semantics: .queryPost,
      body: JSONEncoder().encode(query))
    let result = try JSONDecoder().decode(ApiResponse<MatchedTransferTarget>.self, from: body)
    try requireSuccess(result.success, message: result.localizedMessage ?? "无法匹配目的目录")
    guard let target = result.data else { throw APIError.invalidResponse("缺少目录匹配结果") }
    return MediaIdentifier.normalizedString(target.target_path) == nil ? nil : target
  }

  /// 手动整理
  /// - 对应前端: `MoviePilot-Frontend/src/components/dialog/ReorganizeDialog.vue`
  /// - 应用场景: 执行手动文件整理或重新整理。
  /// - Parameters:
  ///   - form: 包含整理所需全部信息的表单。
  ///   - background: 是否在后台执行整理任务。`true`为后台执行，会立即返回；`false`为前台执行，会等待任务完成。
  func manualTransfer(
    form: ReorganizeForm,
    background: Bool, previous: TransferHistory? = nil
  ) async throws -> TransferSubmissionResult {
    // 按发出写入时核实的协议接收回执，避免途中更新配置改变判定。
    let version = SessionOperation.verifiedMutation?.version ?? backendVersion
    let body = try JSONEncoder().encode(form)
    let endpoint = try buildEndpoint(
      path: "/transfer/manual", params: ["background": String(background)])
    let snapshot = sessionSnapshot()
    do {
      let data = try await bearerRequest(endpoint: endpoint, semantics: .mutation(method: "POST"), body: body)
      let result = try decodeTransferSubmission(data, version: version, reorganize: form.reorganize == true)
      // 部分入队也要刷新。按历史重整时，后端可能已在入队前清理旧目标。
      if result.accepted || form.logid > 0 {
        invalidateTransferReads(from: snapshot, pending: result.hasUnfinishedItems ? form : nil, previous: previous)
      }
      return result
    } catch where APIError.WriteFailure(error) == .unknown {
      // 写入可能已生效。下次读取重新核实，保留原错误供界面阻止重复提交。
      invalidateTransferReads(from: snapshot, pending: form, previous: previous)
      throw error
    }
  }

  private func decodeTransferSubmission(
    _ data: Data, version: BackendVersion, reorganize: Bool
  ) throws -> TransferSubmissionResult {
    if version.confirmed != nil, MoviePilotV2Support.isLegacy(backendVersion: version) {
      // v2 正式提交只回顶层状态，Response.data 默认是空对象。预览明细不能当作提交回执。
      let response = try JSONDecoder().decode(ApiResponse<[String: JSONValue]>.self, from: data)
      guard let success = response.success, response.data?.isEmpty != false else {
        throw APIError.invalidResponse("无法核实整理提交结果")
      }
      return TransferSubmissionResult(success: success, message: response.localizedMessage, items: [])
    }
    let response = try JSONDecoder().decode(ApiResponse<ManualTransferSubmission>.self, from: data)
    guard let success = response.success else { throw APIError.invalidResponse("缺少整理提交状态") }
    if success, reorganize, version.confirmedSupports("v3.0.0"), response.data?.items.isEmpty != false {
      throw APIError.invalidResponse("缺少逐文件整理结果")
    }
    return TransferSubmissionResult(success: success, message: response.localizedMessage,
      items: response.data?.items ?? [])
  }

  func previewManualTransfer(form: ReorganizeForm) async throws -> ManualTransferPreviewData {
    var previewForm = form
    previewForm.preview = true
    let body = try JSONEncoder().encode(previewForm)
    let endpoint = try buildEndpoint(
      path: "/transfer/manual",
      params: ["background": "false"]
    )
    let data = try await bearerRequest(
      endpoint: endpoint,
      semantics: .queryPost,
      body: body
    )
    let response = try JSONDecoder().decode(
      ApiResponse<ManualTransferPreviewData>.self,
      from: data
    )
    try requireSuccess(response.success, message: response.localizedMessage ?? "整理预览失败")
    guard var preview = response.data else {
      throw APIError.invalidResponse("整理预览响应缺少数据")
    }
    preview.message = response.localizedMessage ?? preview.message
    return preview
  }

  /// 获取存储配置
  /// - 对应前端: `MoviePilot-Frontend/src/components/dialog/ReorganizeDialog.vue` (loadStorages)
  /// - 应用场景: 在手动整理弹窗中，加载可用的目标存储（如 local, alipan, rclone 等）列表。
  func fetchStorages() async throws -> [StorageConf] {
    struct ConfigValue: Decodable {
      let value: [StorageConf]
    }
    let data = try await bearerRequest(endpoint: "/system/setting/public/Storages", semantics: .freshRead)
    let config = try await decodeOrUnwrap(ConfigValue.self, from: data)
    return config.value
  }

  func fetchStoragesOptions() async throws -> [StorageConf] {
    return try await sessionCachedValue(sessionScope.reads.storages, key: "storages") {
      try await self.fetchStorages()
    }
  }

  // MARK: - 资源搜索

  // MARK: - Server-Sent Events (SSE) Streaming

  private struct SSEReconnectPolicy: Sendable {
    let delay: Duration
    let maxRetries: Int
  }

  private struct SSETerminalEvent: Error {}

  /// 只在收到事件之前恢复。重连策略和事件消费由各自的流负责。
  private func openSSE(endpoint: () throws -> String) async throws -> URLSession.AsyncBytes {
    let body = try await openStream(.events, authentication: .resourceCookie, cookies: .include, endpoint: endpoint)
    guard case .events(let bytes) = body else { throw APIError.invalidResponse("无效事件流") }
    return bytes
  }

  /// 下载、等待共享认证恢复和重发共用一个期限。超时只取消本次读取。
  func playbackSubtitle(
    limit: Int, deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(300)),
    address: @escaping @MainActor () throws -> URL
  ) async throws -> BoundedFileDownload.File {
    try Task.checkCancellation()
    let remaining = ContinuousClock.now.duration(to: deadline)
    guard remaining > .zero else { throw APIError.networkError(URLError(.timedOut)) }
    let result: Result<BoundedFileDownload.File, Error>? = await PlaybackMetadataLookup.withinTimeout(remaining) { [self] in
      do {
        let file = try await downloadSubtitle(limit: limit) {
          guard ContinuousClock.now < deadline else { throw APIError.networkError(URLError(.timedOut)) }
          return try address()
        }
        return .success(file)
      } catch { return .failure(error) }
    }
    try Task.checkCancellation()
    guard let result, ContinuousClock.now < deadline else { throw APIError.networkError(URLError(.timedOut)) }
    return try result.get()
  }

  /// 每次发送前由连接复核原目标。请求通道只允许向本实例字幕端点发送 Bearer。
  private func downloadSubtitle(limit: Int, address: () throws -> URL) async throws -> BoundedFileDownload.File {
    let body = try await openStream(.file(limit), authentication: .bearer, cookies: .omit) {
      let url = try address()
      guard let server = URL(string: baseURL), MediaServerBaseURL.Origin(server) == MediaServerBaseURL.Origin(url),
        isMoviePilotAPIURL(url, baseURL: baseURL),
        moviePilotEndpointSegments(url, baseURL: baseURL) == ["mediaserver", "stream-subtitle"],
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery
      else { throw APIError.invalidURL }
      return "/mediaserver/stream-subtitle?" + query
    }
    guard case .download(.file(let file)) = body else { throw URLError(.zeroByteResource) }
    return file
  }

  private enum StreamKind { case events, file(Int) }
  private enum StreamBody { case events(URLSession.AsyncBytes), download(BoundedFileDownload.Body) }

  private func openStream(
    _ kind: StreamKind, authentication: MPRequestAuthentication, cookies: ResourceCookiePolicy,
    endpoint: () throws -> String
  ) async throws -> StreamBody {
    try await performMPRequest(authentication: authentication) {
      try await openStreamOnce(kind, endpoint: endpoint(), lease: currentLease(resourceCookie: cookies),
        authentication: authentication)
    }
  }

  private func openStreamOnce(
    _ kind: StreamKind, endpoint: String, lease: APIServiceSessionLease, authentication: MPRequestAuthentication
  ) async throws -> StreamBody {
    try validate(lease)
    guard let url = URL(string: "\(lease.baseURL)/api/v1\(endpoint)") else { throw APIError.invalidURL }
    var request = URLRequest(url: url)
    switch kind {
    case .events:
      request.timeoutInterval = 300
      request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    case .file:
      request.cachePolicy = .reloadIgnoringLocalCacheData
      // 外挂字幕可能由反代实时生成字体子集，首批数据要等整份脚本处理完成。
      request.timeoutInterval = 90
      request.setValue("*/*", forHTTPHeaderField: "Accept")
    }
    if let token = lease.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    let vault = lease.runtime.cookieVault
    let sent = lease.resourceCookie == .include ? vault.request(for: url) : nil
    let cookie = if let sent { sent.header } else { vault.cookieHeader(for: url, excludingResource: true) }
    let distinguishedAtStart = accessPolicy.distinguishesForbidden
    request.setValue(cookie, forHTTPHeaderField: "Cookie")
    request.setValue("zh-CN", forHTTPHeaderField: "X-MoviePilot-Locale")
    request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
    let redirect = redirectDelegate(for: request, lease: lease, semantics: .read)
    let body: StreamBody
    let response: URLResponse
    do {
      switch kind {
      case .events:
        let bytes: URLSession.AsyncBytes
        (bytes, response) = try await lease.runtime.transport.bytes(for: request, delegate: redirect)
        body = .events(bytes)
      case .file(let limit):
        let file: BoundedFileDownload.Body
        (file, response) = try await BoundedFileDownload.download(
          for: request, in: lease.runtime.transport, redirect: redirect, limit: limit)
        body = .download(file)
      }
    } catch {
      try Task.checkCancellation()
      try validate(lease)
      if (error as? URLError)?.code == .dataLengthExceedsMaximum { throw error }
      throw Self.transportFailure(error, redirect: redirect)
    }
    do {
      try Task.checkCancellation()
      guard let response = response as? HTTPURLResponse else { throw APIError.invalidResponse("无效响应") }
      let status = response.statusCode
      // 开流期间可能完成版本核实。已被拒绝或换下的旧凭据仍按发送时的协议判断。
      let current = lease.runtime === runtime && session.ownership.credentialRejected != true
      let businessForbidden = current ? accessPolicy.distinguishesForbidden : distinguishedAtStart
      let challenged = status == 401 || (status == 403 && !businessForbidden)
      try validate(lease, receiving: .read, response: challenged ? response : nil)
      if let failure = redirect.failure(for: response) { throw APIError.untrustedRedirect(failure) }
      guard status == 200 else {
        if challenged {
          throw MPRequestRejection(
            status: status, failure: APIError.unauthorized, vault: lease.runtime.cookieVault,
            resource: authentication == .resourceCookie ? sent : nil)
        }
        try validate(lease)
        let data: Data = switch body {
        case .events(let bytes): await Self.readErrorBody(from: bytes)
        case .download(.error(let data)): data
        case .download(.file): Data()
        }
        if status == 403 {
          try Task.checkCancellation()
          try validate(lease)
          let messages = Self.decodeErrorPayload(from: data)?.allMessages ?? []
          refreshPermissionsAfterDenial(messages: messages)
          throw APIError.confirmedForbidden(statusCode: 403, message: "没有权限")
        }
        try Task.checkCancellation()
        try validate(lease)
        throw Self.httpError(response, payload: Self.decodeErrorPayload(from: data))
      }
      lease.runtime.cookieVault.update(from: response, for: response.url ?? url)
      if lease.token != nil { authRecovery.businessSucceeded(credential: lease.credentialID) }
      return body
    } catch {
      if case .events(let bytes) = body { bytes.task.cancel() }
      throw error
    }
  }

  /// 读取打开 SSE 失败时的错误正文。只用于取服务端文案，因此限制字节数并设硬超时：
  /// 只回状态行不结束正文的响应也必须在超时内结束，不能把开流挂到请求超时。
  /// 逐字节读取显式离开 MainActor（与事件流同一条规则）。
  @concurrent
  private nonisolated static func readErrorBody(
    from bytes: URLSession.AsyncBytes,
    maximumBytes: Int = 8 * 1024,
    timeout: Duration = .seconds(2)
  ) async -> Data {
    await withTaskGroup(of: Data?.self) { group in
      group.addTask {
        var data = Data()
        do {
          for try await byte in bytes {
            data.append(byte)
            if data.count >= maximumBytes { break }
          }
        } catch {
          // 正文只是尽力而为：断流或取消时按已读到的字节继续。
        }
        return data
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        // 超时或被外层取消都要收掉底层请求：读端可能停在尚未到达的字节上。
        bytes.task.cancel()
        return nil
      }
      var data = Data()
      while let result = await group.next() {
        if let result { data = result }
        group.cancelAll()
      }
      return data
    }
  }

  /// 通用 SSE 流式请求
  private func streamSSE<Event: Decodable & Sendable>(
    endpoint: @escaping @MainActor () throws -> String,
    as _: Event.Type,
    reconnectPolicy: SSEReconnectPolicy? = nil,
    isTerminal: (@Sendable (Event) -> Bool)? = nil
  ) -> AsyncThrowingStream<Event, Error> {
    let snapshot = sessionSnapshot()

    return AsyncThrowingStream { continuation in
      let task = Task {
        var retryCount = 0

        while true {
          var shouldReconnect = false

          do {
            try self.validateSessionSnapshot(snapshot)
            let result = try await SessionOperation.$isBackground.withValue(retryCount > 0 || SessionOperation.isBackground) {
              try await self.openSSE(endpoint: endpoint)
            }
            defer { result.task.cancel() }

            // 字节读取/组帧/解码在后台完成，避免每个字节都往返 MainActor。
            // 交付回调在 MainActor 上原子地校验会话并发布，保留切服及取消边界。
            try await SSEEventReader.read(from: result, as: Event.self) { event in
              try Task.checkCancellation()
              try self.validateSessionSnapshot(snapshot)
              continuation.yield(event)
              if isTerminal?(event) == true {
                throw SSETerminalEvent()
              }
            }

            guard reconnectPolicy != nil else {
              continuation.finish()
              return
            }
            shouldReconnect = true
          } catch is SSETerminalEvent {
            continuation.finish()
            return
          } catch {
            if Task.isCancelled {
              continuation.finish()
              return
            }
            if !self.isSessionUnchanged(from: snapshot) || (error as? URLError)?.code == .cancelled {
              continuation.finish(throwing: CancellationError())
              return
            }

            guard reconnectPolicy != nil, Self.isTransientSSEError(error) else {
              continuation.finish(throwing: error)
              return
            }
            shouldReconnect = true
          }

          guard shouldReconnect, let policy = reconnectPolicy else {
            continuation.finish()
            return
          }
          guard retryCount < policy.maxRetries else {
            continuation.finish()
            return
          }
          retryCount += 1

          do {
            try await Task.sleep(for: policy.delay)
          } catch {
            continuation.finish()
            return
          }
        }
      }
      continuation.onTermination = { @Sendable _ in
        task.cancel()
      }
    }
  }

  private nonisolated static func isTransientSSEError(_ error: Error) -> Bool {
    // 只重连传输中断。开流收到明确的 HTTP 错误时，交给调用方决定如何处理。
    let cause = if case APIError.networkError(let wrapped) = error { wrapped } else { error }
    guard let urlError = cause as? URLError else { return false }
    return urlError.code != .cancelled
  }

  /// 流式标题搜索 (SSE)
  func searchTitleStream(keyword: String, sites: String?) -> AsyncThrowingStream<SearchStreamEvent, Error> {
    streamSSE(endpoint: {
      try self.buildEndpoint(path: "/search/title/stream", params: ["keyword": keyword, "sites": sites])
    }, as: SearchStreamEvent.self)
  }

  /// 流式聚合媒体搜索 (SSE)
  func searchMediaStream(
    keyword: String, type: String?, area: String?, title: String?, year: String?, season: Int?, sites: String?
  ) -> AsyncThrowingStream<SearchStreamEvent, Error> {
    streamSSE(endpoint: {
      guard let identity = MediaIdentifier.identity(from: keyword) else { throw APIError.invalidURL }
      return try self.endpointForMediaIdentity(
        pathPrefix: "/search/media",
        identity: identity,
        extraParams: [
          "mtype": type,
          "area": area,
          "title": title,
          "year": year,
          "season": season.map(String.init),
          "sites": sites,
        ],
        suffix: "/stream"
      )
    }, as: SearchStreamEvent.self)
  }

  /// 显式单页资源搜索：逐事件等待消费者完成，既不缓存事件队列，也不重连或 HTTP 重搜。
  func readResourceSearchPage(
    query: ResourceSearchQuery, source: String?, page: Int,
    maximumEventBytes: @escaping @MainActor @Sendable () throws -> Int,
    receive: @escaping @MainActor @Sendable (SearchStreamEvent, Int) async throws -> Void
  ) async throws {
    let bytes = try await openSSE {
      var params: [String: String?] = [
        "sites": query.sites, "manual_paging": "true", "page": String(page), "source": source,
      ]
      if query.isMediaSearch {
        guard let identity = MediaIdentifier.identity(from: query.keyword) else { throw APIError.invalidURL }
        params.merge([
          "mtype": query.type, "area": query.area,
          "title": query.title, "year": query.year, "season": query.season.map(String.init),
        ]) { _, value in value }
        return try endpointForMediaIdentity(
          pathPrefix: "/search/media", identity: identity, extraParams: params, suffix: "/stream")
      }
      params["keyword"] = query.keyword
      return try buildEndpoint(path: "/search/title/stream", params: params)
    }
    let lease = currentLease()
    defer { bytes.task.cancel() }
    try await SSEEventReader.consume(
      from: bytes, as: BoundedResourceSearchEvent.self, maximumEventBytes: maximumEventBytes,
      configureDecoder: { decoder, frameLimit, frameBytes in
        if let frameLimit {
          // 帧上限按剩余预算 / 16 推导；扣除本帧实际临时占用后再限制对象数。
          decoder.userInfo[BoundedResourceSearchEvent.itemLimitKey] = max(0, frameLimit * 16 - frameBytes * 8) / 4096
        }
      }
    ) { bounded, byteCount in
      try Task.checkCancellation()
      try self.validate(lease, receiving: .read)
      try await receive(bounded.event, byteCount)
    }
  }

  /// 进度监听 (SSE)。该端点与搜索流一样按资源 Cookie 鉴权；开流失败与搜索流共用同一条
  /// 认证恢复，允许触发重登——恢复会先用 `/user/current` 确认 Bearer 会话。
  func progressStream(progressKey: String) -> AsyncThrowingStream<SearchStreamEvent, Error> {
    return streamSSE(
      endpoint: { "/system/progress/\(progressKey)" },
      as: SearchStreamEvent.self,
      reconnectPolicy: SSEReconnectPolicy(delay: .seconds(1), maxRetries: 5),
      isTerminal: Self.isTerminalProgressEvent
    )
  }

  private nonisolated static func isTerminalProgressEvent(_ event: SearchStreamEvent) -> Bool {
    event.enable == false || event.type == "done" || event.type == "error"
  }

  /// 降级和补搜沿用发起时的查询类型，普通片名也可能含有冒号。
  func searchResources(_ query: ResourceSearchQuery) async throws -> [Context] {
    let data = try await bearerRequest {
      if query.isMediaSearch {
        guard let identity = MediaIdentifier.identity(from: query.keyword) else { throw APIError.invalidURL }
        return try endpointForMediaIdentity(
          pathPrefix: "/search/media", identity: identity,
          extraParams: [
            "mtype": query.type, "area": query.area, "title": query.title,
            "year": query.year, "season": query.season.map(String.init), "sites": query.sites,
          ])
      }
      return try buildEndpoint(
        path: "/search/title", params: ["keyword": query.keyword, "sites": query.sites])
    }
    return try await decodeOrUnwrap([Context].self, from: data)
  }

  /// 季号或集号只有明确给出且非负时才进入查询。0 是有效季，必须编码成 "0"；缺失则省略。
  static func subtitleSeasonEpisodeQuery(_ value: Int?) -> String? {
    guard let value, value >= 0 else { return nil }
    return String(value)
  }

  func subtitleSearchEndpoint(for request: SubtitleSearchRequest, streaming: Bool) throws -> String {
    switch request.kind {
    case .title(let keyword):
      return try buildEndpoint(
        path: streaming ? "/search/subtitle/title/stream" : "/search/subtitle/title",
        params: [
          "keyword": keyword,
          "sites": request.sites,
        ])
    case .media(let source, let mediaId, let type, let season, let episode):
      return try endpointForMediaIdentity(
        pathPrefix: "/search/subtitle/media",
        identity: MediaIdentity(source: source, mediaId: mediaId),
        extraParams: [
          "mtype": type,
          "season": Self.subtitleSeasonEpisodeQuery(season),
          "episode": Self.subtitleSeasonEpisodeQuery(episode),
          "sites": request.sites,
        ],
        suffix: streaming ? "/stream" : ""
      )
    }
  }

  /// 字幕 SSE 不重连。心跳由收集器忽略；断流回退由会话决定，不在传输层重搜。
  /// 与资源搜索流共用开流逻辑，401 先探测当前用户，403 按后端版本分流。
  func openSubtitleSearchStream(
    _ request: SubtitleSearchRequest
  ) -> AsyncThrowingStream<SubtitleSearchEvent, Error> {
    streamSSE(endpoint: {
      try self.subtitleSearchEndpoint(for: request, streaming: true)
    }, as: SubtitleSearchEvent.self)
  }

  func searchSubtitles(_ request: SubtitleSearchRequest) async throws -> [SubtitleInfo] {
    let data = try await bearerRequest { try subtitleSearchEndpoint(for: request, streaming: false) }
    return try await decodeOrUnwrap([SubtitleInfo].self, from: data)
  }

  func fetchDownloadDirectories() async throws -> [DownloadDirectory] {
    let data = try await bearerRequest(endpoint: "/download/paths")
    return try await decodeOrUnwrap([DownloadDirectory].self, from: data)
  }

  func fetchDownloadDirectoriesOptions() async throws -> [DownloadDirectory] {
    return try await sessionCachedValue(sessionScope.reads.downloads, key: "downloads") {
      try await self.fetchDownloadDirectories()
    }
  }

  /// 服务端按签名链接自行下载字幕到媒体下载目录，不创建下载器任务。
  /// 自动目录传 JSON null；空 body 或 success 不为 true 都不是成功。返回服务端写下的文件路径（旧版没有这个字段时为空）。
  @discardableResult
  func downloadSubtitle(
    subtitle: SubtitleInfo,
    mediaSource: String,
    mediaId: String,
    savePath: String?
  ) async throws -> [String] {
    let body = try JSONEncoder().encode(SubtitleDownloadRequest(
      subtitle: subtitle,
      mediaSource: mediaSource,
      mediaId: mediaId,
      savePath: savePath
    ))
    let data = try await bearerRequest(endpoint: "/download/subtitle", semantics: .mutation(method: "POST"), body: body)
    guard !data.isEmpty else { throw APIError.invalidResponse("字幕下载失败") }
    let response = try decodeSubtitleDownloadResponse(from: data)
    try requireSuccess(response.success, message: response.message ?? "字幕下载失败")
    return response.files
  }

  // MARK: - 详情与订阅

  /// 识别媒体标题（自动识别/猜测）
  /// - 重要区别: 此 API (`/media/recognize`) 用于根据输入的原始标题字符串（如文件名）**自动解析**出结构化信息，类似“猜谜”。
  /// - 对应前端: `MoviePilot-Frontend/src/views/system/NameTestView.vue`
  /// - 应用场景: 名称识别测试页面，用于测试后端的标题识别规则。
  /// - 对比组件: 前端的手动搜索功能由 `MediaIdSelector.vue` UI组件实现，该组件调用 `/media/search` API 来让用户**手动搜索并确认**影视信息。
  /// - tvOS现状: 当前 tvOS 端仅使用了此“自动识别”逻辑，后续审查时需关注其识别准确率是否满足业务场景。
  func recognizeMedia(
    title: String,
    source: MediaSearchSource? = nil
  ) async throws -> RecognizeResponse {
    let data = try await bearerRequest {
      try buildEndpoint(
        path: "/media/recognize",
        params: [
          "title": title,
          backendEndpoints.mediaSourceQueryKey: source?.rawValue,
        ])
    }
    return try await decodeOrUnwrap(RecognizeResponse.self, from: data)
  }

  /// 按片名（+季）在后端找豆瓣条目，返回豆瓣 ID。
  ///
  /// TMDB 详情页拿不到后端给的豆瓣 ID 时用它兜底，只调官方接口、不依赖后端新增路由：
  /// - 带季号：`/media/recognize`，查询词里的「第N季」让后端按电视剧匹配；
  /// - 电影和无季号的剧集：`/media/search` 拿候选，在客户端按已知类型和年份挑选
  ///   （`/media/recognize` 对没有季号标记的片名解析不出类型，后端会把候选全部筛掉）。
  /// 识别不到、类型不符或年份对不上时返回 nil，由调用方决定不再显示评论区。
  ///
  /// 结果按“归一化类型 + 季号 + 年份 + 标题 + 别名（保留原顺序）”记在会话里：查到存 7 天、没查到存 1 小时；
  /// 请求失败不写缓存，下次进入详情页还能再查。
  func recognizeDoubanID(
    title: String,
    aliases: [String] = [],
    year: String? = nil,
    type: String? = nil,
    season: Int? = nil
  ) async throws -> String? {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    // 空白的年份、类型按“没给”处理，缓存键和识别用同一份输入（同 `cachedRecognizedTmdbId`）。
    let year = trimmedNonEmpty([year])
    let type = trimmedNonEmpty([type])
    let normalizedType = type.map { normalizeMediaType($0) } ?? ""
    let normalizedYear = year ?? ""
    // 保留别名原顺序：实际搜索按原顺序取最多三个查询，顺序不同可能得到不同的豆瓣条目，不能合并成同一缓存键。
    let normalizedAliases = aliases
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let key =
      ([normalizedType, season.map(String.init) ?? "nil", normalizedYear, trimmed] + normalizedAliases)
      .map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0 }
      .joined(separator: "|")
    return try await sessionCachedValue(sessionScope.doubanRecognitionCache, key: key) {
      [weak self] in
      guard let self else { throw CancellationError() }
      if let seasonHint = DoubanDiscussionLookupPlan.seasonSuffix(season) {
        // 带季号时标题里的「第N季」让后端把查询解析成电视剧，候选不会被「未知类型」筛掉。
        // 年份由调用方决定：第一季传整剧首播年，后续季传那一季的首播年（取不到就不传）。
        var query = trimmed
        if let year = year?.trimmingCharacters(in: .whitespacesAndNewlines),
          year.count == 4, year.allSatisfy(\.isNumber), !query.contains(year)
        {
          query += " \(year)"
        }
        query += seasonHint
        if let doubanID = try await self.recognizeDoubanIDByRecognition(
          query: query, title: trimmed, aliases: aliases, year: year, type: type, season: season)
        {
          return doubanID
        }
        // 后端识别会先把片名重新解析一遍，豆瓣「片名2」这种分季命名、带标点的片名常被它筛掉；
        // 识别没结果时改用搜索拿候选，在客户端按片名、季号和年份挑。
        return try await self.searchDoubanID(
          title: trimmed, aliases: aliases, year: year, type: type, season: season)
      }
      // 电影和无季号的剧集：`/media/recognize` 拿不到类型，后端会按「未知类型」把候选全部筛掉，
      // 改用官方搜索接口拿候选，在客户端按已知类型和年份挑选。
      return try await self.searchDoubanID(
        title: trimmed, aliases: aliases, year: year, type: type, season: nil)
    }
  }

  /// 带季号的查询走识别接口；返回的条目除了类型，还要核对片名（含别名）、季号和年份。
  /// `/media/recognize` 是种子识别入口，会经过识别词和同名作品匹配，光看「是电视剧 + 有豆瓣 ID」不够。
  private func recognizeDoubanIDByRecognition(
    query: String,
    title: String,
    aliases: [String],
    year: String?,
    type: String?,
    season: Int?
  ) async throws -> String? {
    let snapshot = sessionSnapshot()
    let result = try await recognizeMedia(title: query, source: .douban)
    guard isSessionUnchanged(from: snapshot) else { throw CancellationError() }
    guard let info = result.media_info,
      let doubanID = DoubanDiscussionAvailability.normalizedDoubanID(info.douban_id),
      let recognizedType = DoubanDiscussionAvailability.normalizedMediaType(info.type)
    else { return nil }
    if let type, normalizeMediaType(type) != normalizeMediaType(recognizedType) {
      return nil
    }
    // 后端明确给了 `media_info.season` 时也要和请求季一致（见 `doubanSeasonFieldConflicts`）。
    if Self.doubanSeasonFieldConflicts(info.season, wanted: season) {
      return nil
    }
    // 片名必须和详情里的片名或别名对上（规则见 `MediaTitleMatching.matchedSeason`），
    // 片名写明的季号要是这一季，年份（有的话）相差不超过一年。
    let knownTitles = MediaTitleMatching.bases([title] + aliases)
    guard let match = MediaTitleMatching.matchedSeason(
      of: info.title, knownBases: knownTitles, allowsNumberedSeason: (season ?? 0) >= 1),
      match.fits(season)
    else { return nil }
    if let wantedYear = MediaTitleMatching.year(year),
      let recognizedYear = MediaTitleMatching.year(info.year),
      abs(recognizedYear - wantedYear) > MediaTitleMatching.yearTolerance
    {
      return nil
    }
    return doubanID
  }

  /// 搜索豆瓣候选，按片名（含别名）、季号、类型和年份挑选。
  ///
  /// 后端豆瓣搜索是「标题包含查询词」的匹配（`归途` 会带回 `归途之夜`），只按主标题查还会漏掉
  /// 只用原名/别名收录的条目，所以主标题和别名分别查一次（最多 3 条查询），
  /// 候选再按归一化片名、季号、类型和年份核对。
  private func searchDoubanID(
    title: String,
    aliases: [String],
    year: String?,
    type: String?,
    season: Int?
  ) async throws -> String? {
    // TMDB 原名有「毛骗 第二季 (2011)」这种季号后再跟年份的写法：先去掉和条目年份相同的年份，
    // 季号才在末尾。搜索词和比对候选用的片名都从这一份来，否则搜到了正确条目也对不上。
    // 季号夹在片名中间的（「某剧 第二季 English Title」）不处理：去掉中间的字容易误删正常片名。
    let titles = ([title] + aliases).map { MediaTitleMatching.removingYear($0, year: year) ?? $0 }
    let knownTitles = MediaTitleMatching.bases(titles)
    guard !knownTitles.isEmpty else { return nil }
    let wantedType = type.map { normalizeMediaType($0) }

    var queries: [String] = []
    var seenQueries = Set<String>()
    for raw in titles {
      // 搜索词去掉写明的季号：后端搜到的电视剧会全部被补上搜索词里的「第N季」并写进 `season`
      // （不管条目实际是哪一季），片名里的季号就不再可信。后端按不带季号的片名匹配，去掉不影响召回。
      guard let value = DoubanDiscussionIdentity.normalized(MediaTitleMatching.removingSeasonSuffix(raw))
      else { continue }
      guard seenQueries.insert(value.lowercased()).inserted else { continue }
      queries.append(value)
      if queries.count >= 3 { break }
    }

    var candidates: [MediaInfo] = []
    var seenIDs = Set<String>()
    for query in queries {
      let snapshot = sessionSnapshot()
      let batch = try await searchMedia(query: query, source: .douban)
      guard isSessionUnchanged(from: snapshot) else { throw CancellationError() }
      for result in batch {
        guard let doubanID = DoubanDiscussionAvailability.normalizedDoubanID(result.douban_id)
        else { continue }
        guard seenIDs.insert(doubanID).inserted else { continue }
        candidates.append(result)
      }
      // 这一批里有同年候选就定了；只有容差候选时先留着，等后面的查询（别名）有没有同年的。
      if let doubanID = pickDoubanCandidate(
        candidates, knownTitles: knownTitles, season: season, wantedType: wantedType, year: year,
        allowYearTolerance: false)
      {
        return doubanID
      }
    }
    return pickDoubanCandidate(
      candidates, knownTitles: knownTitles, season: season, wantedType: wantedType, year: year,
      allowYearTolerance: true)
  }

  /// 豆瓣候选自带的季号字段和要找的季冲突：识别和搜索两个入口共用。片名比对只看标题写明的季，
  /// 识别词或服务端缓存改写查询后可能出现标题写这一季、字段却是另一季的回包，两边都给了才比。
  nonisolated static func doubanSeasonFieldConflicts(_ candidateSeason: Int?, wanted: Int?) -> Bool {
    guard let candidateSeason, let wanted else { return false }
    return candidateSeason != wanted
  }

  /// 从候选里挑出可用条目：片名必须与已知片名或别名对上、写明的季号是要找的这一季，类型一致；
  /// 给了年份时先找同年，`allowYearTolerance` 时才接受相差一年，都对不上就不凑数。
  private func pickDoubanCandidate(
    _ candidates: [MediaInfo],
    knownTitles: Set<String>,
    season: Int?,
    wantedType: String?,
    year: String?,
    allowYearTolerance: Bool
  ) -> String? {
    let matched = candidates.filter { result in
      guard !Self.doubanSeasonFieldConflicts(result.season, wanted: season) else { return false }
      guard let match = MediaTitleMatching.matchedSeason(
        of: result.title, knownBases: knownTitles, allowsNumberedSeason: (season ?? 0) >= 1),
        match.fits(season)
      else { return false }
      guard let wantedType else { return true }
      guard let resultType = result.type else { return false }
      return normalizeMediaType(resultType) == wantedType
    }
    guard !matched.isEmpty else { return nil }

    guard let wantedYear = MediaTitleMatching.year(year) else {
      return DoubanDiscussionAvailability.normalizedDoubanID(matched[0].douban_id)
    }
    if let exact = matched.first(where: { MediaTitleMatching.year($0.year) == wantedYear }) {
      return DoubanDiscussionAvailability.normalizedDoubanID(exact.douban_id)
    }
    guard allowYearTolerance else { return nil }
    let nearMatch = matched.first { candidate in
      guard let candidateYear = MediaTitleMatching.year(candidate.year) else { return false }
      return abs(candidateYear - wantedYear) <= MediaTitleMatching.yearTolerance
    }
    return nearMatch.flatMap {
      DoubanDiscussionAvailability.normalizedDoubanID($0.douban_id)
    }
  }

  /// 获取媒体详情
  /// - 对应前端: MoviePilot-Frontend/src/views/discover/MediaDetailView.vue
  /// - 应用场景: 影视剧详情页的主接口，获取最全的媒体信息。
  ///
  /// 结果在会话内共享 12 小时（读取不续期），详情页预载、播放元数据查询和 Top Shelf 按媒体身份共用。
  /// 请求需要登录态，所以缓存只在会话内存里，换账号随作用域拆除；不能显示的空详情不缓存。
  /// 每条详情带着整份原始回包，占内存不小：只取个别字段的入口（例如补海报）传 `storesInDetailCache: false`，
  /// 已有缓存照读，没有时请求但不写入，只把要用的字段记进自己的小缓存。
  func fetchMediaDetail(
    media: MediaInfo, forceRefresh: Bool = false, storesInDetailCache: Bool = true
  ) async throws -> MediaInfo {
    guard let identity = media.identity else { throw APIError.invalidURL }
    let fallback = backendEndpoints.includesDetailTitleFallback && !MediaIdentifier.isBuiltIn(identity.source)
    let key = SessionScope.DetailQuery(identity: identity, type: media.type,
      fallbackTitle: fallback ? media.title : nil, fallbackYear: fallback ? media.year : nil)
    let scope = sessionScope
    let cache = scope.mediaDetailCache
    let result = try await sessionCachedValue(cache, key: key, forceRefresh: forceRefresh,
      // 补图的空结果单独计时。到期后不能再从 12 小时的无图详情里取到同一个空结果。
      acceptsCachedValue: { storesInDetailCache || $0.poster_path?.nilIfBlank != nil || $0.backdrop_path?.nilIfBlank != nil },
      retainResult: storesInDetailCache) { [weak self] in
      guard let self else { throw CancellationError() }
      let foregroundOwner: @MainActor @Sendable () -> Bool = { [weak self] in
        self?.activeSessionScope?.mediaPreloader.hasForegroundRead(for: key) == true
      }
      return try await SessionOperation.$hasForegroundOwner.withValue(foregroundOwner) {
        try await self.loadDetail(key, title: media.title, year: media.year)
      }
    }
    if storesInDetailCache, result.hasDisplayableDetail, !cache.isRefreshFallback(for: key),
      identity.source == "themoviedb", let id = Int(identity.mediaId), id > 0,
      result.tmdb_id == nil || result.tmdb_id == id {
      let artwork = TmdbArtwork(result, id: id)
      if artwork.hasImage || (forceRefresh && artwork.confirmedEmpty) {
        let artworkKey = "\(media.type ?? "")|\(id)"
        if scope.tmdbArtworkCache.cachedValue(for: artworkKey) != artwork {
          scope.tmdbArtworkCache.replace(artwork, for: artworkKey)
        }
      }
    }
    return result
  }

  private func loadDetail(_ key: SessionScope.DetailQuery, title: String?, year: String?) async throws -> MediaInfo {
    let data = try await bearerRequest(preserveRecoveryFailure: true) {
      var params: [String: String?] = ["type_name": key.type]
      if backendEndpoints.includesDetailTitleFallback {
        params["title"] = title
        params["year"] = year
      }
      return try endpointForMediaIdentity(pathPrefix: "/media", identity: key.identity, extraParams: params)
    }
    return try await decodeOrUnwrap(MediaInfo.self, from: data)
  }

  /// 获取人物详情
  /// - 对应前端: `MoviePilot-Frontend/src/views/discover/PersonDetailView.vue`
  /// - 应用场景: 导演、演员的人物详情页。
  /// - ⚠️ 参数说明:
  ///   - `source`: **数据源，决定API的路由**。前端直接将其作为路径的一部分。
  func fetchPersonDetail(personId: String, source: String?) async throws -> Person {
    let sourcePath = try personSourcePath(source)
    let endpoint = "/\(sourcePath)/person/\(personId)"
    return try await readPage(sessionScope.reads.people, endpoint: endpoint)
  }

  /// 获取人物参演作品
  /// - 对应前端: `MoviePilot-Frontend/src/views/discover/PersonCardListView.vue` (通过路由拼装 apipath)
  /// - 应用场景: 人物详情页下方展示的其参演/导演作品列表。
  /// - ⚠️ 参数说明:
  ///   - `source`: **数据源，决定API的路由**。
  func fetchPersonCredits(personId: String, source: String?, page: Int = 1) async throws
    -> [MediaInfo]
  {
    let sourcePath = try personSourcePath(source)
    let endpoint = try buildEndpoint(
      path: "/\(sourcePath)/person/credits/\(personId)",
      params: ["page": String(page)])
    return try await readPage(sessionScope.reads.works, endpoint: endpoint, first: page == 1)
  }

  private func personSourcePath(_ source: String?) throws -> String {
    guard let source else { throw APIError.invalidURL }
    switch source {
    case "themoviedb":
      return "tmdb"
    case "douban", "bangumi", "anilist":
      return source
    default:
      throw APIError.invalidURL
    }
  }

  /// 获取媒体演员
  /// - 对应前端: `MoviePilot-Frontend/src/pages/credits.vue` (调用 `PersonCardListView.vue` 进行分页加载)
  /// - 应用场景: 影视详情页按 Web 的 TMDB、豆瓣、Bangumi、AniList 字段顺序展示演员，支持分页加载。
  func fetchMediaActors(detail: MediaInfo, page: Int) async throws -> [Person] {
    guard let identity = detail.auxiliaryContentIdentity else { return [] }
    let path: String
    if identity.source == "themoviedb" {
      let type = detail.type ?? ""
      path = "tmdb/credits/\(identity.mediaId)/\(type)"
    } else if identity.source == "douban" {
      let type = detail.type ?? ""
      path = "douban/credits/\(identity.mediaId)/\(type)"
    } else if identity.source == "bangumi" {
      path = "bangumi/credits/\(identity.mediaId)"
    } else if identity.source == "anilist" {
      path = "anilist/credits/\(identity.mediaId)"
    } else {
      return []
    }

    let endpoint = try buildEndpoint(path: "/\(path)", params: ["page": String(page)])
    return try await readPage(sessionScope.reads.actors, endpoint: endpoint, first: page == 1)
  }

  /// 获取豆瓣短评
  /// - 对应前端: `MoviePilot-Frontend/src/views/discover/MediaCommentView.vue`
  ///   （`start` 是条目偏移量，不是页码；`count` 固定 10）。
  /// - 对应后端: `app/api/endpoints/douban.py` 的 `douban_interests`，只要求登录态。
  /// - 应用场景: 媒体详情页「短评 / 影评」区块默认的短评分类，进入详情页即拉第一页。
  func fetchDoubanComments(
    doubanId: String,
    typeName: String,
    start: Int,
    count: Int = DoubanDiscussionAvailability.pageSize
  ) async throws -> DoubanCommentPage {
    let endpoint = try doubanDiscussionEndpoint(
      kind: "interests",
      doubanId: doubanId,
      typeName: typeName,
      start: start,
      count: count
    )
    return try await readPage(sessionScope.reads.comments, endpoint: endpoint, first: start == 0)
  }

  /// 获取豆瓣影评
  /// - 对应后端: `app/api/endpoints/douban.py` 的 `douban_reviews`。
  /// - 应用场景: 与 Web 一样按需加载，用户切到「影评」胶囊（或短评为空自动切换）时才请求。
  /// - 注意: `abstract` 只是豆瓣返回的摘要，不是影评全文。
  func fetchDoubanReviews(
    doubanId: String,
    typeName: String,
    start: Int,
    count: Int = DoubanDiscussionAvailability.pageSize
  ) async throws -> DoubanReviewPage {
    let endpoint = try doubanDiscussionEndpoint(
      kind: "reviews",
      doubanId: doubanId,
      typeName: typeName,
      start: start,
      count: count
    )
    return try await readPage(sessionScope.reads.reviews, endpoint: endpoint, first: start == 0)
  }

  /// 短评/影评共用的分页端点：`/douban/{kind}/{doubanid}/{type_name}?start=&count=`。
  /// 豆瓣 ID 与中文类型各自按单个路径段编码一次（`/` 等分隔符也会被转义）。
  private func doubanDiscussionEndpoint(
    kind: String,
    doubanId: String,
    typeName: String,
    start: Int,
    count: Int
  ) throws -> String {
    guard
      let encodedId = encodeMediaIDPathSegment(doubanId),
      !encodedId.isEmpty,
      let encodedType = encodeMediaIDPathSegment(typeName),
      !encodedType.isEmpty
    else {
      throw APIError.invalidURL
    }
    return try buildEndpoint(
      path: "/douban/\(kind)/\(encodedId)/\(encodedType)",
      params: ["start": String(max(0, start)), "count": String(max(1, count))]
    )
  }

  /// 获取 RSS 站点列表
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SubscribeEditDialog.vue
  /// - 应用场景: 在 **订阅编辑对话框** 中，作为“订阅站点”下拉菜单的数据源。
  func fetchSites() async throws -> [Site] {
    let data = try await bearerRequest(endpoint: "/site/rss")
    return try await decodeOrUnwrap([Site].self, from: data)
  }

  func fetchSitesOptions() async throws -> [Site] {
    return try await sessionCachedValue(sessionScope.reads.sites, key: "sites") {
      try await self.fetchSites()
    }
  }

  /// 不传分页参数。v3.3.5 起 /site/ 也可能只包含供搜索使用的启用站点。
  func fetchAllSites() async throws -> [Site] {
    let data = try await bearerRequest(endpoint: "/site/")
    return try await decodeOrUnwrap([Site].self, from: data)
  }

  func fetchSearchableSites() async throws -> SearchSiteScope {
    let snapshot = sessionSnapshot()
    // 来源变化时 SessionScope 会使缓存失效，合并请求重读时在闭包内取最新策略。
    let scope = try await credentialBoundValue(sessionScope.searchableSites, key: "search") { [weak self] attempt in
      guard let self else { throw CancellationError() }
      // 请求发出和结果交付时都已核实，才能用这份列表裁剪选择。
      let requestSession = self.session
      let result = try await self.loadSearchableSites(policy: self.accessPolicy, snapshot: snapshot, cachedRead: attempt)
      return result.limited(to: requestSession)
    }
    return scope.limited(to: session)
  }

  private func loadSearchableSites(
    policy: AccessPolicy, snapshot: APIServiceSessionSnapshot, cachedRead: MPCachedRead
  ) async throws -> SearchSiteScope {
    let source = policy.searchSiteSource
    func load(_ endpoint: String) async throws -> [Site] {
      // 核验凭据时的拒绝不能当成站点接口的权限回复。
      let data = try await bearerRequest(cachedRead: cachedRead, preserveRecoveryFailure: true) {
        // 来源改变时交回已失效的站点缓存，由新一代加载按当前范围重选端点。
        guard source == accessPolicy.searchSiteSource else { throw CancellationError() }
        return endpoint
      }
      return try await decodeOrUnwrap([Site].self, from: data)
    }
    switch source {
    case .unavailable: return .unavailable
    case .rss: break
    case .site, .legacySite, .unverifiedSite:
      do {
        let sites = try await load("/site/")
        return SearchSiteScope(sites: sites, range: policy.searchSiteRange(for: sites))
      } catch let error as APIError where source != .site {
        try validateSessionSnapshot(snapshot)
        guard accessPolicy.searchSiteSource == source else { throw error }
        switch error {
        case .confirmedForbidden(403, _): break
        // v2.15.6 的管理权限拒绝返回 400，其他 400 仍按原错误处理。
        case .httpStatus(400, let message?, _)
          where !policy.distinguishesForbidden && Self.permissionDenials.contains(message): break
        default: throw error
        }
        Logger.warning("[APIService] 无权读取站点配置，改用旧版订阅站点")
      }
    }
    return SearchSiteScope(sites: try await load("/site/rss"), range: .subscription)
  }

  /// 获取手动整理可选的媒体库目录
  /// - 对应前端: MoviePilot-Frontend/src/api/storage.ts（`listTransferDirectories({ directory_type: 'library' })`）
  /// - 应用场景: 手动整理选择目标媒体库目录
  /// - 版本: `/storage/directories` 自 v3.0.0 起才有；v2 和版本读不出时回退公开目录配置
  ///   （新行为版本限制：读不出不走新接口，旧接口在 v3 上仍然可用）。回退分支没有
  ///   `directory_type` 过滤，返回全量目录，由调用方按 `library_path` 是否为空筛出媒体库。
  /// - 权限: v3.3.5 起该接口走 `storage.settings`，要求「管理 + 文件管理」（功能开关
  ///   未单独配置时继承管理）；从整理记录提交整理走 `transfer.history`，只要求
  ///   「管理 + 历史记录」。两者可以不一致，调用方必须容忍本接口 403，不能把目录
  ///   读不到当成整个页面加载失败。
  func fetchLibraryDirectories() async throws -> [TransferDirectoryConf] {
    struct ConfigValue: Decodable {
      let value: [TransferDirectoryConf]

      private enum CodingKeys: String, CodingKey {
        case value
      }

      init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // 公开设置接口始终返回 value；缺键是协议不匹配，不能静默当成空目录。
        guard container.contains(.value) else {
          throw DecodingError.keyNotFound(
            CodingKeys.value,
            DecodingError.Context(
              codingPath: container.codingPath, debugDescription: "公开目录配置缺少 value 键"))
        }
        value = try container.decodeIfPresent([TransferDirectoryConf].self, forKey: .value) ?? []
      }
    }
    enum Endpoint {
      case structured
      case publicConfig
    }

    // 认证恢复后的重发会重新执行 endpoint 闭包，按最后一次实际发出的接口解码；
    // 不在请求返回后重新读版本，避免重登期间版本变化时把一种回包交给另一种结构解。
    var endpoint: Endpoint?
    let data = try await bearerRequest(semantics: .freshRead) {
      if BackendVersionGate.isAvailableForReading(since: "v3.0.0", version: backendVersion) {
        endpoint = .structured
        return try buildEndpoint(path: "/storage/directories", params: ["directory_type": "library"])
      }
      endpoint = .publicConfig
      return "/system/setting/public/Directories"
    }
    guard let endpoint else { throw APIError.invalidResponse("目录接口未选择") }
    switch endpoint {
    case .structured:
      return try await decodeOrUnwrap([TransferDirectoryConf].self, from: data)
    case .publicConfig:
      return try await decodeOrUnwrap(ConfigValue.self, from: data).value
    }
  }

  /// 电视剧默认订阅配置里的包含规则。试看订阅创建时包含规则写成拒绝所有资源，写试看规则时没指定包含规则就换回它；
  /// 其余默认项 MoviePilot 新建订阅时已经填好。
  func fetchDefaultTvSubscribeInclude() async throws -> String? {
    struct Config: Decodable { let include: String? }
    struct ConfigValue: Decodable { let value: Config? }
    let data = try await bearerRequest(endpoint: "/system/setting/public/DefaultTvSubscribeConfig")
    let config = try await decodeOrUnwrap(ConfigValue.self, from: data)
    return MediaIdentifier.normalizedString(config.value?.include)
  }

  /// 获取配置的搜索站点 (IndexerSites)
  func fetchIndexerSites() async throws -> [Int] {
    struct ConfigValue: Decodable {
      let value: [Int]?
    }
    let data = try await bearerRequest(endpoint: "/system/setting/public/IndexerSites")
    let config = try await decodeOrUnwrap(ConfigValue.self, from: data)
    return config.value ?? []
  }

  private func fetchUserRules(_ endpoint: String) async throws -> Data {
    guard accessPolicy.canReadRules else { throw APIError.requestRejected("没有权限") }
    return try await bearerRequest(semantics: .freshRead) {
      guard accessPolicy.canReadRules else { throw CancellationError() }
      return endpoint
    }
  }

  /// 获取用户定义的搜索过滤规则组
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SubscribeEditDialog.vue
  /// - 应用场景: 这是一个通用接口，Vue在多个场景中被调用以获取过滤规则组下拉选项：1. **订阅编辑对话框**中的“过滤规则组”。
  func fetchFilterRuleGroups() async throws -> [FilterRuleGroup] {
    if !accessPolicy.isAdministrator {
      struct Groups: Decodable { let rule_groups: [LossyDecodable<FilterRuleGroup>] }
      let data = try await fetchUserRules("/rule/groups?include_usage=false")
      let groups = try await decodeOrUnwrap(Groups.self, from: data).rule_groups
      guard accessPolicy.canReadRules else { throw CancellationError() }
      return groups.compactMap(\.value).filter { MediaIdentifier.normalizedString($0.name) != nil }
    }
    struct ConfigValue: Decodable {
      let value: [FilterRuleGroup]?
    }
    let data = try await bearerRequest(endpoint: "/system/setting/UserFilterRuleGroups", semantics: .freshRead)
    let config = try await decodeOrUnwrap(ConfigValue.self, from: data)
    // 从未配置过规则组的后端返回 null；不能当成解码失败，否则设置页和试看补齐都跑不起来。
    return config.value ?? []
  }

  func fetchFilterRuleGroupsOptions(forceRefresh: Bool = false) async throws -> [FilterRuleGroup] {
    guard accessPolicy.canReadRules else { throw CancellationError() }
    let cache = sessionScope.reads.groups
    // 试看设置会依据组是否存在更新提醒。最新结果即使为空，也不能再让普通表单读到旧组。
    if forceRefresh { cache.removeCachedValue(forKey: "groups") }
    let values = try await sessionCachedValue(cache, key: "groups", forceRefresh: forceRefresh) {
      try await self.fetchFilterRuleGroups()
    }
    guard accessPolicy.canReadRules else { throw CancellationError() }
    return values
  }

  /// 获取全局「订阅规则组」（仅超管）：订阅自己没有规则组时，MoviePilot 用它筛选。
  func fetchSubscribeFilterRuleGroups() async throws -> [String] {
    struct ConfigValue: Decodable {
      let value: [String]?
    }
    let data = try await bearerRequest(endpoint: "/system/setting/SubscribeFilterRuleGroups")
    let config = try await decodeOrUnwrap(ConfigValue.self, from: data)
    return config.value ?? []
  }

  /// 获取自定义过滤规则列表
  /// - 对应后端: CustomFilterRules 配置项
  /// - 应用场景: 在设置页面加载可用的自定义规则列表，供用户选择后用于前端资源搜索结果的过滤。
  func fetchCustomFilterRules() async throws -> [CustomRule] {
    if !accessPolicy.isAdministrator {
      struct Rules: Decodable { let rules: [LossyDecodable<CustomRule>] }
      let data = try await fetchUserRules("/rule/custom?include_group_refs=false")
      let entries = try await decodeOrUnwrap(Rules.self, from: data).rules
      guard accessPolicy.canReadRules else { throw CancellationError() }
      return CustomFilterRulesResponse.validRules(in: entries)
    }
    let data = try await bearerRequest(endpoint: "/system/setting/CustomFilterRules")
    let config = try await decodeOrUnwrap(CustomFilterRulesResponse.self, from: data)
    return config.value
  }

  // MARK: - 试看过滤规则自动配置

  /// 新增自定义过滤规则（仅超管）。规则 ID 只能用字母数字，不能与内置规则或已有规则重名。
  func createCustomFilterRule(id: String, name: String, include: String?, seeders: String?) async throws {
    let body = try JSONEncoder().encode(
      CustomRuleCreateBody(rule_id: id, name: name, include: include, seeders: seeders))
    let data = try await bearerRequest(endpoint: "/rule/custom", semantics: .mutation(method: "POST"), body: body)
    try validateRuleMutation(data, fallback: "MoviePilot 拒绝新增过滤规则")
  }

  /// 新增过滤规则组（仅超管）。
  func createFilterRuleGroup(_ group: FilterRuleGroup) async throws {
    let body = try JSONEncoder().encode(group)
    let data = try await bearerRequest(endpoint: "/rule/groups", semantics: .mutation(method: "POST"), body: body)
    try validateRuleMutation(data, fallback: "MoviePilot 拒绝新增过滤规则组")
    activeSessionScope?.reads.groups.invalidateAll()
  }

  /// 规则写接口统一返回 `{success, message}`；失败时不抛网络错误，而是 success=false。
  private func validateRuleMutation(_ data: Data, fallback: String) throws {
    let result = try JSONDecoder().decode(ActionResponse.self, from: data)
    try requireSuccess(result.success, message: result.localizedMessage ?? fallback)
  }

  /// 获取剧集分组信息（针对部分长篇动漫）
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SubscribeSeasonDialog.vue, MoviePilot-Frontend/src/components/dialog/SubscribeEditDialog.vue
  /// - 应用场景: 在前端，有两个地方会用到：1. **季订阅弹窗**中，用于展示所有可供选择的剧集组（如“司法岛篇”）。 2. **订阅配置编辑弹窗**中，当编辑一个电视剧订阅时，作为“剧集组”下拉框的数据源，允许用户修改该订阅所属的剧集组。
  func fetchEpisodeGroups(tmdbId: Int, forceRefresh: Bool = false) async throws -> [EpisodeGroup] {
    let endpoint = "/media/groups/\(tmdbId)"
    return try await sessionCachedValue(sessionScope.episodeGroupsCache, key: endpoint, forceRefresh: forceRefresh) { [weak self] in
      guard let self else { throw CancellationError() }
      let data = try await self.bearerRequest(endpoint: endpoint)
      return try await self.decodeOrUnwrap([EpisodeGroup].self, from: data)
    }
  }

  /// 获取标准电视剧的各季基础信息
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SubscribeSeasonDialog.vue (getMediaSeasons)
  /// - 应用场景: 在前端的季订阅弹窗中，当用户**未**选择任何特殊的“剧集组”时，调用此 API 获取并展示该剧集在 TMDB 上定义的标准分季信息（S01, S02 等）。
  func getMediaSeasons(
    media: MediaInfo, allSeasons: Bool = false, forceRefresh: Bool = false
  ) async throws -> [TmdbSeason] {
    guard let identity = media.identity else {
      // 遵循 Vue 逻辑，如果无法生成媒体身份，则不发起请求，返回空数组
      return []
    }
    let key = SessionScope.SeasonQuery(
      identity: identity, title: media.title, year: media.year, season: allSeasons ? nil : media.season)
    return try await getMediaSeasons(query: key, forceRefresh: forceRefresh)
  }

  func getMediaSeasons(query key: SessionScope.SeasonQuery, forceRefresh: Bool = false) async throws -> [TmdbSeason] {
    return try await sessionCachedValue(
      sessionScope.mediaSeasonsCache, key: key.cacheKey, forceRefresh: forceRefresh,
      acceptsCachedValue: { !$0.isEmpty }
    ) { [weak self] in
      guard let self else { throw CancellationError() }
      let data = try await self.bearerRequest {
        let spec = self.backendEndpoints.mediaSeasonsEndpoint(
          identity: key.identity, title: key.title, year: key.year, season: key.season.map(String.init))
        return try self.buildEndpoint(path: spec.path, params: spec.params)
      }
      return try await self.decodeOrUnwrap([TmdbSeason].self, from: data)
    }
  }

  /// 获取特定剧集组（如长篇连载划分的部/篇）下的季信息
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SubscribeSeasonDialog.vue (getGroupSeasons)
  /// - 应用场景: 在前端的季订阅弹窗中，当用户从下拉列表中**选择**了某个“剧集组”（如“司法岛篇”）后，调用此 API 以获取该组专属的分季信息。
  func getGroupSeasons(groupId: String, forceRefresh: Bool = false) async throws -> [TmdbSeason] {
    let endpoint = "/media/group/seasons/\(groupId)"
    // 与标准季表相同：空结果可能是后端查询失败，不跨页面复用。
    return try await sessionCachedValue(
      sessionScope.groupSeasonsCache, key: endpoint, forceRefresh: forceRefresh,
      acceptsCachedValue: { !$0.isEmpty }
    ) { [weak self] in
      guard let self else { throw CancellationError() }
      let data = try await self.bearerRequest(endpoint: endpoint)
      return try await self.decodeOrUnwrap([TmdbSeason].self, from: data)
    }
  }

  func tmdbEpisodesEndpoint(tmdbID: Int, season: Int, episodeGroup: String?) throws -> String {
    try buildEndpoint(path: "/tmdb/\(tmdbID)/\(season)", params: ["episode_group": trimmedNonEmpty([episodeGroup])])
  }

  /// 缓存齐全时切换编排可直接展示。强刷失败留下的旧目录只能用于展示，不能据此排除其他编排。
  func groupListCacheStatus(tmdbID: Int, seasons: Set<Int>) -> (loaded: Bool, unverified: Set<Int>) {
    let key = "/media/groups/\(tmdbID)"
    guard let groups = sessionScope.episodeGroupsCache.cachedValue(for: key) else { return (false, []) }
    var loaded = true
    var unverified: Set<Int> = sessionScope.episodeGroupsCache.isRefreshFallback(for: key) ? seasons : []
    for group in groups where group.episode_count != 0 {
      let catalogKey = "/media/group/seasons/\(group.id)"
      if sessionScope.groupSeasonsCache.isRefreshFallback(for: catalogKey) { unverified = seasons }
      guard let catalog = sessionScope.groupSeasonsCache.cachedValue(for: catalogKey),
        !catalog.isEmpty else { loaded = false; continue }
      for season in catalog.compactMap(\.season_number) where seasons.contains(season) {
        guard let key = try? tmdbEpisodesEndpoint(tmdbID: tmdbID, season: season, episodeGroup: group.id),
          sessionScope.tmdbEpisodesCache.cachedValue(for: key) != nil else { loaded = false; continue }
        if sessionScope.tmdbEpisodesCache.isRefreshFallback(for: key) { unverified.insert(season) }
      }
    }
    return (loaded, unverified)
  }

  /// 只读当前会话中指定编排的集表，不等待在途请求。起播查默认顺序时不传剧集组。
  func cachedTmdbEpisodes(tmdbID: Int, season: Int, episodeGroup: String? = nil) -> [TmdbEpisode]? {
    guard let key = try? tmdbEpisodesEndpoint(tmdbID: tmdbID, season: season, episodeGroup: episodeGroup) else { return nil }
    return sessionScope.tmdbEpisodesCache.cachedValue(for: key)
  }

  /// 获取某一季的全部集（TMDB），选了剧集组时按剧集组的季。
  /// - 对应前端: MoviePilot-Frontend/src/views/discover/MediaDetailView.vue (loadSeasonEpisodes)
  /// - 应用场景: 详情页集列表；按集播放的上一集、下一集
  /// - 备注: 选了剧集组时 `season` 是组内季号，返回的 `episode_number` 是组内序号，`season_number` 仍是 TMDB 原季号；
  ///   v3.2.6 起每集带 TMDB 单集 ID（`id`），不随剧集组变化。
  func fetchTmdbEpisodes(
    tmdbID: Int, season: Int, episodeGroup: String?, forceRefresh: Bool = false
  ) async throws -> [TmdbEpisode] {
    let endpoint = try tmdbEpisodesEndpoint(tmdbID: tmdbID, season: season, episodeGroup: episodeGroup)
    return try await sessionCachedValue(
      sessionScope.tmdbEpisodesCache, key: endpoint, forceRefresh: forceRefresh
    ) { [weak self] in
      guard let self else { throw CancellationError() }
      let data = try await self.bearerRequest(endpoint: endpoint)
      return try await self.decodeOrUnwrap([TmdbEpisode].self, from: data)
    }
  }

  /// 批量检查媒体服务器中已入库的季、集状态
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SubscribeSeasonDialog.vue
  /// - 应用场景: 在前端的 **分季订阅弹窗** 中，实时标记哪些季“已入库”、“部分缺失”或“完全缺失”。
  func checkSeasonsNotExists(mediaInfo: MediaInfo, forDisplay: Bool = false) async throws -> [NotExistMediaInfo] {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let body = try encoder.encode(mediaInfo)
    guard forDisplay else { return try await readMissingSeasons(body) }
    return try await sessionCachedValue(sessionScope.reads.missing, key: .init(body, media: mediaInfo)) {
      try await self.readMissingSeasons(body)
    }
  }

  private func readMissingSeasons(_ body: Data) async throws -> [NotExistMediaInfo] {
    let data = try await bearerRequest(semantics: .queryPost, body: body) {
      guard self.accessPolicy.canCheckMissingSeasons else { throw CancellationError() }
      return "/mediaserver/notexists"
    }
    return try await decodeOrUnwrap([NotExistMediaInfo].self, from: data)
  }

  /// 写入可能已生效时只让当前会话的订阅消费者重新读取，调用方仍收到原错误。
  private func makeSubscriptionMutation<Result>(
    endpoint: String, method: String, body: Data? = nil,
    requiring requirement: MutationRequirement = .fixed,
    removing target: SessionScope.RemovedSubscription? = nil,
    decode: (Data) throws -> Result = { (data: Data) -> Data in data }
  ) async throws -> Result {
    let snapshot = sessionSnapshot()
    do {
      let data = try await bearerRequest(
        endpoint: endpoint, semantics: .mutation(method: method), body: body, requiring: requirement)
      return try decode(data)
    } catch where !(error is CancellationError) && APIError.WriteFailure(error) == .unknown {
      try validateSessionSnapshot(snapshot)
      invalidateSubscriptionCaches(removing: target)
      NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
      throw error
    }
  }

  private func performSubscriptionEdit(
    endpoint: String, method: String, body: Data? = nil,
    removing target: SessionScope.RemovedSubscription?
  ) async throws -> (success: Bool, message: String?) {
    let result = try await makeSubscriptionMutation(
      endpoint: endpoint, method: method, body: body, removing: target
    ) { data in
      // 只有明确拒绝才允许回滚草稿或重试搜索，缺少标记时按回执丢失处理。
      let response = try JSONDecoder().decode(ActionResponse.self, from: data)
      guard let success = response.success else { throw APIError.invalidResponse("订阅操作响应缺少成功标记") }
      return (success: success, message: response.localizedMessage)
    }
    if result.success { invalidateSubscriptionCaches(removing: target) }
    return result
  }

  /// 更新订阅编辑草稿（PUT /subscribe/）；新增订阅使用 addSubscription。
  /// v3 只提交变化字段，v2 必须提交完整快照，差异由 `backendEndpoints.subscriptionUpdateBody` 承担。
  /// 先补核版本再构造正文。仍未确认时停止，避免误用全量写回或清空 v2 配置。
  func saveSubscription(original: Subscribe, draft: Subscribe) async throws -> (
    success: Bool, message: String?
  ) {
    let requirement = SubscribeIdentityResetConfirmation.requirement(original: original, draft: draft)
    return try await withVerifiedMutation(requiring: requirement) {
      if draft.type != original.type, !accessPolicy.canSubscribe(to: draft.type) {
        throw APIError.requestRejected("当前账号没有这类订阅的权限")
      }
      let body = try backendEndpoints.subscriptionUpdateBody(original: original, draft: draft)
      let changed = SubscribeIdentityResetConfirmation.invalidatesMenuAliases(original: original, draft: draft)
      return try await performSubscriptionEdit(
        endpoint: "/subscribe/", method: "PUT", body: body,
        removing: changed ? original.id.map(SessionScope.RemovedSubscription.record) : nil)
    }
  }

  /// 新增订阅（简单模式）
  /// - 对应前端: `MoviePilot-Frontend/src/components/cards/MediaCard.vue` (主要实现), `MoviePilot-Frontend/src/components/dialog/SubscribeSeasonDialog.vue`
  /// - 应用场景: 在媒体卡片或详情页点击“订阅”图标进行快速订阅。
  ///   - **订阅电影时**: 直接调用此 API，请求中的 `season` 参数为 null。
  ///   - **订阅电视剧分季时**: 会先弹出 `SubscribeSeasonDialog.vue` 分季选择框。用户确认后，前端遍历所选的每一季，并为每一季都单独调用一次此 API，每次传入对应的 `season` 编号。
  func addSubscription(request: SubscribeRequest) async throws -> Int {
    try await createSubscription(
      endpoint: "/subscribe/", body: JSONEncoder().encode(request),
      requiring: .createSubscription(request.type), action: "新增订阅")
  }

  /// 创建和复用都要拿到明确的正 ID 才能继续读回、暂停或编辑。回执不完整时由写入入口通知列表核对。
  private func createSubscription(
    endpoint: String, body: Data, requiring requirement: MutationRequirement, action: String
  ) async throws -> Int {
    struct Receipt: Decodable { let id: Int? }
    let id = try await makeSubscriptionMutation(
      endpoint: endpoint, method: "POST", body: body, requiring: requirement
    ) { data in
      let response: ApiResponse<Receipt>
      do {
        response = try JSONDecoder().decode(ApiResponse<Receipt>.self, from: data)
      } catch {
        throw APIError.decodingError(error)
      }
      try requireSuccess(response.success, message: response.localizedMessage ?? action + "失败")
      guard let id = response.data?.id, id > 0 else { throw APIError.invalidResponse(action + "响应缺少 ID") }
      return id
    }
    invalidateSubscriptionCaches()
    return id
  }

  /// 某一类型已完成的全部订阅。普通账号只会拿到自己的。
  /// - 对应前端: `MoviePilot-Frontend/src/components/dialog/SubscribeHistoryDialog.vue`
  /// - 应用场景: 订阅页的「历史」。
  /// - 备注: 接口只按完成时间排序，同一秒完成的几条在页与页之间可能换位置，重复的只留一条。
  /// 删除前核对单条记录时，按原类型读到该编号所在页即可。历史没有按编号查询的接口。
  func fetchSubscriptionHistory(
    type: SubscriptionHistoryType, matchingID id: Int? = nil
  ) async throws -> [SubscriptionHistoryRecord] {
    guard let path = encodeMediaIDPathSegment(type.rawValue) else { throw APIError.invalidURL }
    let pageSize = 200
    var records: [SubscriptionHistoryRecord] = []
    var ids = Set<Int>()
    var page = 1
    while true {
      let endpoint = try buildEndpoint(
        path: "/subscribe/history/\(path)", params: ["page": String(page), "count": String(pageSize)])
      let data = try await bearerRequest(endpoint: endpoint, semantics: id == nil ? .read : .freshRead)
      let entries = try await decodeOrUnwrap([LossyDecodable<SubscriptionHistoryRecord>].self, from: data)
      let fresh = try LossyDecodable.validValues(entries).filter { ids.insert($0.id).inserted }
      if let id {
        if let record = fresh.first(where: { $0.id == id }) { return [record] }
      } else {
        records += fresh
      }
      // 不满一页就是到底了；整页都读过说明服务器没按页给，再读也是这些。
      if entries.count < pageSize || fresh.isEmpty { return records }
      page += 1
    }
  }

  /// 按历史记录里的设置再订阅一次，和 Web 一样把整条记录原样交回去，由后端去掉系统字段。
  /// 这部已经在订阅里时返回那条订阅的编号。
  func resubscribe(_ record: SubscriptionHistoryRecord) async throws -> Int {
    try await createSubscription(
      endpoint: "/subscribe/", body: JSONEncoder().encode(record.raw),
      requiring: .createSubscription(record.subscribe.type), action: "重新订阅")
  }

  /// 删除一条历史记录，不影响下载任务和已下载的文件。
  func deleteSubscriptionHistory(id: Int) async throws -> (success: Bool, message: String?) {
    try await performSubscriptionEdit(endpoint: "/subscribe/history/\(id)", method: "DELETE", removing: nil)
  }

  func createEpisodeTrialSubscription(
    _ request: EpisodeTrialCreateSubscription
  ) async throws -> EpisodeTrialCreateReceipt {
    struct Receipt: Decodable { let id: Int? }
    let data = try await makeSubscriptionMutation(
      endpoint: "/subscribe/", method: "POST", body: JSONEncoder().encode(request))
    let response = try JSONDecoder().decode(ApiResponse<Receipt>.self, from: data)
    if response.success == false, (response.data?.id ?? 0) == 0 { return .rejected }
    guard response.success == true, let id = response.data?.id, id > 0 else { return .unconfirmed }
    invalidateSubscriptionCaches()
    // 新建和同季已有都返回成功和 ID，提示语会随版本变，由调用方读回这条订阅按标记区分。
    return .accepted(id)
  }

  func searchEpisodeTrialSubscription(id: Int) async throws -> EpisodeTrialSearchReceipt {
    struct Receipt: Decodable {
      let batch_id: String?
      let batch_ids: [String]
      let single: Bool
      let target_count: Int
    }
    let data = try await makeSubscriptionMutation(endpoint: "/subscribe/search/\(id)", method: "POST")
    let response = try JSONDecoder().decode(ApiResponse<Receipt>.self, from: data)
    if response.success == false, response.data == nil { return .rejected }
    // MoviePilot 回复里 `batch_id` 是 `batch_ids` 的第一项；单条订阅的搜索列表里只有这一次的批次。
    // 试看订阅是暂停的，不会被并进全量搜索的批次。没填 `batch_id`、列表里只有一个批次时也认。
    guard response.success == true, let receipt = response.data, receipt.single, receipt.target_count == 1,
      let batchID = receipt.batch_id ?? (receipt.batch_ids.count == 1 ? receipt.batch_ids.first : nil),
      receipt.batch_ids == [batchID], EpisodeTrialBatch.isValidID(batchID)
    else { return .unconfirmed }
    invalidateSubscriptionCaches()
    return .scheduled(batchID)
  }

  func fetchEpisodeTrialBatch(id: String) async throws -> EpisodeTrialBatch {
    guard EpisodeTrialBatch.isValidID(id) else { throw APIError.invalidURL }
    let data = try await bearerRequest(endpoint: "/subscribe/execution/batches/\(id)")
    let batch = try await decodeOrUnwrap(EpisodeTrialBatch.self, from: data)
    guard batch.batch_id == id, batch.total_count > 0 else {
      throw APIError.invalidResponse("试看搜索批次无法确认")
    }
    return batch
  }

  /// 停止试看订阅的这次搜索，只停还没越过下载提交那一步的任务。批次已结束或找不到时后端返回 success=false，
  /// 调用方须再查一次批次确认已结束，才能删除订阅。
  func cancelEpisodeTrialBatch(id: String) async throws -> Bool {
    guard EpisodeTrialBatch.isValidID(id) else { throw APIError.invalidURL }
    let data = try await makeSubscriptionMutation(endpoint: "/subscribe/execution/batches/\(id)/cancel", method: "PUT")
    return try decodeStrictActionResponseSync(from: data).success
  }

  /// 通过订阅 ID 删除订阅
  /// - 对应前端: 1. `MoviePilot-Frontend/src/components/dialog/SubscribeEditDialog.vue` 2. `MoviePilot-Frontend/src/views/subscribe/SubscribeListView.vue`
  /// - 应用场景: 1. 在订阅编辑弹窗中点击“取消订阅”按钮。 2. 在订阅列表页进行批量删除操作时并发调用。
  func deleteSubscription(id: Int) async throws -> Bool {
    try await deleteSubscriptionResult(id: id).success
  }

  /// 按订阅 ID 删除，失败时带上 MoviePilot 给的原因。
  func deleteSubscriptionResult(id: Int) async throws -> (success: Bool, message: String?) {
    return try await performSubscriptionEdit(
      endpoint: "/subscribe/\(id)", method: "DELETE", removing: .record(id))
  }

  /// 通过媒体 ID 和季数删除订阅
  /// - 对应前端: `MoviePilot-Frontend/src/components/cards/MediaCard.vue` (主要实现), `MoviePilot-Frontend/src/views/discover/MediaDetailView.vue`
  /// - 应用场景: 在详情页或媒体卡片上，取消对该媒体的订阅（点击已激活的心形图标）。
  func deleteSubscription(media: MediaInfo, season: Int?) async throws -> Bool {
    try await deleteSubscriptionResult(media: media, season: season).success
  }

  func deleteSubscriptionResult(media: MediaInfo, season: Int?) async throws -> (
    success: Bool, message: String?
  ) {
    guard let identity = media.identity else {
      // 遵循 Vue 逻辑，如果无法生成媒体身份，则不发起请求，返回失败
      return (false, "媒体身份不完整")
    }
    return try await deleteSubscriptionResult(identity: identity, season: season)
  }

  /// 通过已归一化的主媒体 ID 和季数删除订阅
  /// - 对应前端: `MoviePilot-Frontend/src/views/discover/MediaDetailView.vue` 的 `removeSubscribe`
  /// - 应用场景: 保持 Web 的媒体级删除语义，使用共享身份解析结果。
  func deleteSubscription(mediaId: String, season: Int?) async throws -> Bool {
    try await deleteSubscriptionResult(mediaId: mediaId, season: season).success
  }

  func deleteSubscriptionResult(
    mediaId: String,
    season: Int?
  ) async throws -> (
    success: Bool, message: String?
  ) {
    guard let identity = MediaIdentifier.identity(from: mediaId) else {
      return (false, "媒体身份不完整")
    }
    return try await deleteSubscriptionResult(identity: identity, season: season)
  }

  private func deleteSubscriptionResult(
    identity: MediaIdentity,
    season: Int?
  ) async throws -> (
    success: Bool, message: String?
  ) {
    return try await withVerifiedMutation(requiring: .subscription) {
      let spec = try backendEndpoints.mediaSubscriptionDeleteEndpoint(identity: identity, season: season)
      return try await performSubscriptionEdit(
        endpoint: try buildEndpoint(path: spec.path, params: spec.params),
        method: "DELETE", removing: .media(identity, season: season))
    }
  }

  /// 复用（Fork）一个订阅分享
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/ForkSubscribeDialog.vue (doFork)
  /// - 应用场景: 在"订阅分享"中，点击"复用"按钮，基于分享的配置创建一个新的个人订阅。
  func forkSubscription(share: SubscribeShare) async throws -> Int {
    try await createSubscription(
      endpoint: "/subscribe/fork", body: JSONEncoder().encode(share), requiring: .fork, action: "复用订阅")
  }

  /// 暂停或恢复订阅状态
  /// - 对应前端: 1. `MoviePilot-Frontend/src/components/cards/SubscribeCard.vue` 2. `MoviePilot-Frontend/src/views/subscribe/SubscribeListView.vue`
  /// - 应用场景: 1. 在订阅列表页对单个卡片进行“暂停/恢复”切换。 2. 在订阅列表页进行批量暂停/恢复操作时并发调用。
  func updateSubscriptionStatus(
    id: Int,
    state: String
  ) async throws -> (
    success: Bool, message: String?
  ) {
    let endpoint = try buildEndpoint(path: "/subscribe/status/\(id)", params: ["state": state])
    return try await performSubscriptionEdit(endpoint: endpoint, method: "PUT", removing: nil)
  }

  /// 立即触发订阅搜索
  /// - 对应前端: MoviePilot-Frontend/src/components/cards/SubscribeCard.vue (searchSubscribe)
  /// - 应用场景: 用户在订阅列表手动点击“搜索”按钮，强制后端立即针对该条目执行一次资源检索。
  func searchSubscription(id: Int) async throws -> Bool {
    return try await withVerifiedMutation(requiring: .subscription) {
      // v2 使用 GET，v3 使用 POST，两者都会提交任务。
      try await performSubscriptionEdit(
        endpoint: "/subscribe/search/\(id)", method: backendEndpoints.subscriptionMaintenanceMethod, removing: nil
      ).success
    }
  }

  /// 重置订阅状态（重新开始）
  /// - 对应前端: MoviePilot-Frontend/src/components/cards/SubscribeCard.vue (resetSubscribe)
  /// - 应用场景: 清除该条目的已下载/已入库记录，使其状态回到初始，通常用于重新洗版或出错后重试。
  func resetSubscription(id: Int) async throws -> (
    success: Bool, message: String?
  ) {
    return try await withVerifiedMutation(requiring: .subscription) {
      try await performSubscriptionEdit(
        endpoint: "/subscribe/reset/\(id)", method: backendEndpoints.subscriptionMaintenanceMethod, removing: nil)
    }
  }

  /// 获取单条订阅详情
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/SubscribeEditDialog.vue
  /// - 应用场景: 编辑订阅前获取完整订阅配置
  func fetchSubscription(id: Int) async throws -> Subscribe {
    guard let subscription = try await fetchSubscriptionIfPresent(id: id) else {
      throw APIError.invalidResponse("订阅详情缺少匹配的有效 ID，请刷新后重试")
    }
    return subscription
  }

  /// 按 ID 读订阅。MoviePilot 对不存在或当前账号无权查看的订阅返回空对象，这时返回 nil；
  /// 返回了别的 ID 仍按无法确认抛错。
  func fetchSubscriptionIfPresent(id: Int) async throws -> Subscribe? {
    let data = try await bearerRequest(endpoint: "/subscribe/\(id)", semantics: .freshRead)
    let subscription = try await decodeOrUnwrap(Subscribe.self, from: data)
    if id > 0, subscription.id == nil { return nil }
    guard id > 0, subscription.id == id else {
      throw APIError.invalidResponse("订阅详情缺少匹配的有效 ID，请刷新后重试")
    }
    return subscription
  }

  /// 查询特定媒体（及特定季）命中的订阅摘要
  /// - 对应前端: `MoviePilot-Frontend/src/components/cards/MediaCard.vue` 和 `MoviePilot-Frontend/src/views/discover/MediaDetailView.vue` 的 `checkSubscribe`
  /// - 应用场景: 状态检查、编辑定位，以及详情页 Header 取消订阅前的严格身份确认。
  /// - 备注: 状态查询附带标题、年份和类型。v3.0.10-1 起，电影和电视剧（含 TMDB）
  ///   在精确身份未命中时都会回退：有年份时优先精确年份，其次匹配年份为空的订阅；
  ///   没有年份时只匹配年份为空的订阅。解析媒体级删除目标时必须关闭该回退，
  ///   避免同名记录成为取消目标。`mediaId` 恒为本次查询使用的媒体身份；
  ///   只有严格匹配后才冻结实际记录，删除时使用订阅编号。
  ///   原始 ID + fallback TMDB 的解析顺序由调用方控制。
  func fetchSubscriptionLookup(
    media: MediaInfo,
    season: Int? = nil,
    includeVideoMetadataFallback: Bool = true,
    requireExactMovieIdentity: Bool = false,
    cachedRead: MPCachedRead? = nil
  ) async throws -> SubscriptionLookupResult? {
    struct SubscribeLookupResp: Codable {
      let id: Int?
      let type: String?
      let season: Int?
      let tmdbid: Int?
      let doubanid: String?
      let bangumiid: Int?
      let anilistid: Int?
      let media_source: String?
      let media_id: String?
      let mediaid: String?
      let username: String?
      let date: String?
      let episode_group: String?
      let music_type: String?

      /// 响应是否给出了可确认的订阅归属：canonical 成对身份，或任一可用的专用 ID。
      /// 只回答“有没有”，不再把响应身份当作删除目标。
      var hasResolvedIdentity: Bool {
        if let source = media_source, !source.isEmpty,
          let id = media_id, !id.isEmpty
        {
          return true
        }
        return MediaIdentifier.apiMediaId(
          tmdbId: MediaIdentifier.truthyNumericIdentifier(tmdbid),
          doubanId: doubanid,
          bangumiId: MediaIdentifier.truthyNumericIdentifier(bangumiid),
          anilistId: MediaIdentifier.truthyNumericIdentifier(anilistid),
          fallbackMediaId: mediaid
        ) != nil
      }
    }
    guard let identity = media.identity else {
      // 遵循 Vue 逻辑，如果无法生成媒体身份，则不发起请求
      return nil
    }
    // 各版本 Web 都附带 title/year/mtype；v3.0.10-1 前的后端只在自身条件满足时使用回退参数，
    // 多发的参数会被忽略，所以这里不按后端版本区分。
    let usesVideoMetadataFallback = !requireExactMovieIdentity && includeVideoMetadataFallback
      && (media.type == "电影" || media.type == "电视剧")
    var origin = subscriptionOrigin
    let data = try await bearerRequest(semantics: .freshRead, cachedRead: cachedRead) {
      origin = subscriptionOrigin
      return try endpointForMediaIdentity(
        pathPrefix: "/subscribe/media",
        identity: identity,
        extraParams: [
          "season": season.map(String.init),
          "title": requireExactMovieIdentity ? nil : media.title,
          "year": usesVideoMetadataFallback ? media.year : nil,
          "mtype": requireExactMovieIdentity ? "电影" : (usesVideoMetadataFallback ? media.type : nil),
        ]
      )
    }
    let resp = try await decodeOrUnwrap(SubscribeLookupResp.self, from: data)
    guard let id = resp.id else { return nil }
    var exactTarget: SubscriptionWriteTarget?
    if requireExactMovieIdentity {
      let recordedIdentity = MediaIdentifier.resolve(
        source: resp.media_source, mediaId: resp.media_id, tmdbId: resp.tmdbid,
        doubanId: resp.doubanid, bangumiId: resp.bangumiid, anilistId: resp.anilistid,
        legacyMediaId: resp.mediaid
      )
      // 上游也能按共同的 TMDB 身份命中另一来源的订阅。
      let matchesTMDB = identity.source == "themoviedb"
        && recordedIdentity?.source != "themoviedb"
        && MediaIdentifier.validNumericIdentifier(resp.tmdbid).map(String.init) == identity.mediaId
      guard id > 0, resp.type == "电影", resp.season == season, let recordedIdentity,
        recordedIdentity == identity || matchesTMDB
      else { return nil }
      // 跨来源命中时，记录自己的来源和本次命中的 TMDB 编号都必须保持一致。
      exactTarget = SubscriptionWriteTarget(
        id: id, origin: origin, identity: recordedIdentity, fallbackName: nil,
        matchedTMDB: matchesTMDB ? resp.tmdbid : nil, type: "电影", season: resp.season,
        episodeGroup: resp.episode_group, musicType: resp.music_type,
        username: resp.username, date: resp.date)
    }
    return SubscriptionLookupResult(
      id: id, mediaId: identity.mediaKey, isResolvedMediaId: resp.hasResolvedIdentity, exactTarget: exactTarget)
  }

  /// 为带共享映射的电影冻结精确订阅记录，优先原始来源。
  /// 精确查询只看媒体身份；目标与原始来源是同一身份（没有映射时传自身）就只查一次。
  func fetchExactMovieSubscription(for media: MediaInfo, mappedTo target: MediaInfo) async throws
    -> SubscriptionWriteTarget?
  {
    let snapshot = sessionSnapshot()
    // 仅允许明确的电影使用快捷取消。未知类型即使命中同号记录，也无法证明它是用户要删的条目。
    guard normalizeMediaType(media.type ?? "") == "movie" else { return nil }
    let candidates = target.identity == media.identity ? [media] : [media, target]
    for candidate in candidates where normalizeMediaType(candidate.type ?? "") == "movie" {
      let result = try await fetchSubscriptionLookup(
        media: candidate, requireExactMovieIdentity: true
      )
      try validateSessionSnapshot(snapshot)
      if let target = result?.exactTarget { return target }
    }
    return nil
  }

  /// 查询特定媒体（及特定季）命中的订阅 ID
  /// - 对应前端: `MoviePilot-Frontend/src/components/cards/MediaCard.vue` 和 `MoviePilot-Frontend/src/views/discover/MediaDetailView.vue` 的 `checkSubscribe`
  /// - 应用场景: 媒体卡片和详情页 Header 查询订阅状态。
  /// - 备注: 默认状态检查只需要 ID；需要真实媒体归属时请使用 `fetchSubscriptionLookup(media:season:)`。
  func fetchSubscriptionID(media: MediaInfo, season: Int? = nil) async throws -> Int? {
    try await fetchSubscriptionLookup(
      media: media,
      season: season
    )?.id
  }

  /// 检查特定媒体（及特定季）是否已在用户的订阅列表中
  /// - 对应前端: `MoviePilot-Frontend/src/components/cards/MediaCard.vue` (主要实现), `MoviePilot-Frontend/src/views/discover/MediaDetailView.vue`
  /// - 应用场景: 进入详情页或媒体卡片进入视窗时懒加载调用，用于实时检查并更新“心形”订阅按钮的状态。
  /// - 备注: 默认复用短 TTL Bool 缓存；取消订阅后的状态校准等实时场景应传入 `forceRefresh: true`。
  func checkSubscription(
    media: MediaInfo,
    season: Int? = nil,
    forceRefresh: Bool = false,
    requireExactMovieIdentity: Bool = false,
    verifiedSince: ContinuousClock.Instant? = nil
  ) async throws -> Bool {
    guard let identity = media.identity else { return false }
    let key = SessionScope.SubscriptionQuery(
      identity: identity, type: media.type, season: season, exact: requireExactMovieIdentity,
      title: requireExactMovieIdentity ? nil : media.title,
      year: !requireExactMovieIdentity && (media.type == "电影" || media.type == "电视剧") ? media.year : nil)
    return try await credentialBoundValue(
      sessionScope.subscriptionStatusCache,
      key: key,
      forceRefresh: forceRefresh, verifiedSince: verifiedSince
    ) { [weak self] attempt in
      guard let self else { throw CancellationError() }
      return try await self.fetchSubscriptionLookup(
        media: media, season: season, requireExactMovieIdentity: requireExactMovieIdentity, cachedRead: attempt
      ) != nil
    }
  }

  /// 拉取当前用户的所有订阅列表
  /// - 对应前端: `MoviePilot-Frontend/src/views/subscribe/SubscribeListView.vue`, `MoviePilot-Frontend/src/views/subscribe/FullCalendarView.swift`
  /// - 应用场景: 1. **订阅列表页面** (`SubscribeListView`) 的核心数据源。 2. **日历视图** (`FullCalendarView`) 的数据源。 (注: 全局搜索栏不直接调用此API)
  func fetchSubscriptions(
    forceRefresh: Bool = false, verifiedSince: ContinuousClock.Instant? = nil
  ) async throws -> [Subscribe] {
    return try await credentialBoundValue(
      subscriptionSnapshotCache,
      key: "subscriptions",
      forceRefresh: forceRefresh, verifiedSince: verifiedSince
    ) { [weak self] attempt in
      guard let self else { throw CancellationError() }
      let data = try await self.bearerRequest(semantics: .freshRead, cachedRead: attempt) {
        "/subscribe/"
      }
      return try await self.decodeListResponse([Subscribe].self, from: data)
    }
  }

  /// 订阅日历的起始版本。
  nonisolated static let subscriptionCalendarMinimumVersion = "v3.2.1"
  /// 订阅活动的起始版本。
  nonisolated static let subscriptionActivityMinimumVersion = "v3.1.5"

  /// 一段日期内各订阅的更新日期，包含 `start`、不包含 `end`。接口一次最多给 93 天，更长的分段读。
  /// - 对应前端: `MoviePilot-Frontend/src/views/subscribe/FullCalendarView.vue`
  /// - 应用场景: 订阅日历、订阅卡片上的「今天更新」，以及判断播出过的集有没有下到。
  /// - 备注: 后端第一次要逐部查元数据，很慢，等待时间和 Web 一样放到 120 秒。
  func fetchSubscriptionCalendar(_ query: SubscriptionCalendarQuery) async throws -> [SubscriptionCalendarEvent] {
    guard accessPolicy.canReadSubscriptionCalendar else { throw CancellationError() }
    return try await sessionCachedValue(sessionScope.subscriptionCalendarCache, key: query) { [weak self] in
      var events: [SubscriptionCalendarEvent] = []
      var windowStart = query.start
      let end = query.end
      while windowStart < end {
        let windowEnd = min(end, SubscriptionCalendarClock.key(byAdding: 93, to: windowStart) ?? end)
        var received = 0
        var page = 1
        while true {
          guard let self, self.accessPolicy.canReadSubscriptionCalendar else { throw CancellationError() }
          let endpoint = try self.buildEndpoint(
            path: "/subscribe/calendar",
            params: ["start": windowStart, "end": windowEnd, "page": String(page), "count": "200"])
          // HTTP 地址不含季号和剧集组；只复用上面按订阅目标隔离的会话缓存。
          let data = try await self.bearerRequest(endpoint: endpoint, semantics: .freshRead, timeoutInterval: 120)
          let result = try await self.decodeOrUnwrap(SubscriptionCalendarPage.self, from: data)
          events += result.items
          received += result.receivedCount
          guard result.receivedCount > 0, received < result.total else { break }
          page += 1
        }
        windowStart = windowEnd
      }
      return events
    }
  }

  /// 一条订阅的活动记录，新的在前。
  /// - 对应前端: `MoviePilot-Frontend/src/components/dialog/SubscribeActivityDialog.vue`
  /// - 应用场景: 订阅状态面板的「最近活动」和没有下载的原因。
  /// - 备注: 已移到历史的要传 `isHistory`，这时 `id` 是历史编号。
  func fetchSubscriptionActivity(
    id: Int, isHistory: Bool = false, kind: String? = nil, before cursor: String? = nil, limit: Int
  ) async throws -> SubscriptionActivityPage {
    let endpoint = try buildEndpoint(
      path: "/subscribe/\(id)/activity",
      params: ["history": isHistory ? "true" : nil, "kind": kind, "before": cursor, "limit": String(limit)])
    let data = try await bearerRequest(endpoint: endpoint)
    return try await decodeOrUnwrap(SubscriptionActivityPage.self, from: data)
  }

  /// 一条剧集订阅里已经有下载文件或媒体库文件的集。
  /// - 对应前端: `MoviePilot-Frontend/src/components/dialog/SubscribeFilesDialog.vue`
  /// - 应用场景: 日历和状态面板补查订阅前就在媒体库里的集。
  func fetchSubscriptionObtainedEpisodes(_ target: SubscriptionEpisodeFilesTarget) async throws -> Set<Int> {
    struct Files: Decodable {
      struct Episode: Decodable {
        let download: [JSONValue]?
        let library: [JSONValue]?
      }
      let episodes: [String: Episode]
    }
    let scope = sessionScope
    let session = sessionSnapshot()
    return try await sessionCachedValue(scope.subscriptionFilesCache, key: target) { [weak self] in
      guard let self else { throw CancellationError() }
      return try await scope.withSubscriptionFileScan {
        try self.validateSessionSnapshot(session)
        let data = try await self.bearerRequest(endpoint: "/subscribe/files/\(target.subscription.id)", semantics: .freshRead)
        let files = try await self.decodeOrUnwrap(Files.self, from: data)
        return Set(files.episodes.compactMap { key, episode in
          (episode.download ?? []).isEmpty && (episode.library ?? []).isEmpty ? nil : Int(key)
        })
      }
    }
  }

  /// 全部下载器里正在下载的任务。
  /// - 应用场景: 订阅卡片上的下载进度。不传下载器名称时后端合并返回全部下载器的任务。
  func fetchSubscriptionDownloads() async throws -> [SubscriptionDownloadTask] {
    let data = try await bearerRequest(endpoint: "/download/")
    let entries = try await decodeOrUnwrap([LossyDecodable<SubscriptionDownloadTask.Entry>].self, from: data)
    return try LossyDecodable.validValues(entries).compactMap(\.task)
  }

  /// 服务器上的所有用户，仅管理员可读。
  /// - 对应前端: MoviePilot-Frontend/src/views/subscribe/SubscribeListView.vue
  func fetchUsers() async throws -> [ServerUser] {
    try await sessionCachedValue(sessionScope.serverUsersCache, key: "users") { [weak self] in
      guard let self else { throw CancellationError() }
      let data = try await bearerRequest(endpoint: "/user/")
      return try LossyDecodable.validValues(await decodeOrUnwrap([LossyDecodable<ServerUser>].self, from: data))
    }
  }

  /// 已安装的插件，仅管理员可读。
  func fetchInstalledPlugins() async throws -> [InstalledPlugin] {
    try await sessionCachedValue(sessionScope.installedPluginsCache, key: "installed") { [weak self] in
      guard let self else { throw CancellationError() }
      let endpoint = try buildEndpoint(path: "/plugin/", params: ["state": "installed"])
      let data = try await bearerRequest(endpoint: endpoint)
      return try LossyDecodable.validValues(await decodeOrUnwrap([LossyDecodable<InstalledPlugin>].self, from: data))
    }
  }

  /// 添加下载任务
  /// - 对应前端: MoviePilot-Frontend/src/components/dialog/AddDownloadDialog.vue
  /// - 应用场景: 在资源搜索结果中选择特定条目后，将其推送到后端下载器执行下载。
  /// - 识别失败时后端返回 `success: false` 且 `data.requires_confirmation = true`（v3.0.0 起，
  ///   v2 没有这个字段），由调用方确认后带 `allow_unrecognized` 重发，与 Web 的确认流程一致。
  func addDownload(payload: AddDownloadRequest) async throws -> (
    success: Bool, message: String?, requiresConfirmation: Bool
  ) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .prettyPrinted
    let body = try encoder.encode(payload)

    let endpoint = payload.media_in == nil ? "/download/add" : "/download/"
    let requiresV3 = payload.allow_unrecognized == true || payload.torrent_in.media_id != nil
    let data = try await bearerRequest(
      endpoint: endpoint, semantics: .mutation(method: "POST"), body: body,
      requiring: requiresV3 ? .v3Download : .fixed)

    return try decodeAddDownloadResponseSync(from: data)
  }

  /// `/download/add` 除通用 envelope 外还要读 `data.requires_confirmation`：未识别资源只有
  /// 用户确认后带 `allow_unrecognized` 重发才会真正受理。`success` / `message` 仍严格解码，
  /// 畸形响应失败关闭；`data` 只用来判断是否要确认，缺失或形状不对按不需要确认处理。
  nonisolated private func decodeAddDownloadResponseSync(from data: Data) throws -> (
    success: Bool, message: String?, requiresConfirmation: Bool
  ) {
    struct Payload: Decodable {
      let requires_confirmation: Bool?
    }
    struct Response: Decodable {
      let success: Bool?
      let message: String?
      let message_i18n: String?
      let data: Payload?

      private enum CodingKeys: String, CodingKey {
        case success, message, message_i18n, data
      }

      init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        success = try container.decodeIfPresent(Bool.self, forKey: .success)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        message_i18n = try container.decodeIfPresent(String.self, forKey: .message_i18n)
        data = try? container.decodeIfPresent(Payload.self, forKey: .data)
      }
    }
    let response = try JSONDecoder().decode(Response.self, from: data)
    guard let success = response.success else { throw APIError.invalidResponse("添加下载响应缺少成功标记") }
    return (
      success,
      trimmedNonEmpty([response.message_i18n, response.message]),
      !success && (response.data?.requires_confirmation ?? false)
    )
  }

  /// 获取订阅的海报图片 URL
  private func configuredDisplayImageURL(_ value: String?) -> URL? {
    displayImageURL(
      value,
      baseURL: baseURL,
      useImageCache: useImageCache,
      bangumiProxyEnabled: settings?.BANGUMI_PROXY_ENABLE?.value == true,
      bangumiImageDomain: settings?.BANGUMI_IMAGE_DOMAIN
    )
  }

  func getSubscribePosterImageUrl(_ subscribe: Subscribe) -> URL? {
    return getSubscribePosterImageUrl(poster: subscribe.poster)
  }

  func getSubscribePosterImageUrl(poster: String?) -> URL? {
    guard let poster, !isDefaultPlaceholderImageURL(poster) else { return nil }
    return configuredDisplayImageURL(poster)
  }

  /// 豆瓣评论作者头像的可显示地址。
  /// - 豆瓣头像域名对非同源 Referer 返回 418，必须统一走后端图片代理（与 Web 的
  ///   `getDisplayImageUrl` 一致），绝不能把原始地址直接交给图片组件。
  func getDoubanCommentAvatarImageUrl(_ avatar: String?) -> URL? {
    guard let avatar = DoubanDiscussionIdentity.normalized(avatar) else { return nil }
    return configuredDisplayImageURL(avatar)
  }

  /// 插件图标，与 Web 相同：网络图片经后端代理，其余是 Web 前端自带的文件。
  func pluginIconURL(_ icon: String?) -> URL? {
    guard let icon = MediaIdentifier.normalizedString(icon) else { return nil }
    if icon.hasPrefix("http") {
      guard let encoded = encodeURIComponent(icon) else { return nil }
      return URL(string: "\(baseURL)/api/v1/system/img/1?imgurl=\(encoded)\(useImageCache ? "&cache=true" : "")")
    }
    guard let path = icon.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
    return URL(string: "\(baseURL)/plugin_icon/\(path)")
  }

  /// 获取订阅分享的海报图片 URL
  func getSubscribeSharePosterImageUrl(_ share: SubscribeShare) -> URL? {
    return getSubscribePosterImageUrl(poster: share.poster)
  }

  /// 获取媒体海报图片 URL
  func getPosterImageUrl(_ media: MediaInfo) -> URL? {
    return getPosterImageUrl(posterPath: media.poster_path)
  }

  func getPosterImageUrl(posterPath: String?) -> URL? {
    guard let posterPath, !isDefaultPlaceholderImageURL(posterPath) else { return nil }
    let url = posterPath.replacingOccurrences(of: "original", with: "w500")

    return configuredDisplayImageURL(url)
  }

  /// 获取海报原始 URL（不降尺寸），作为降尺寸版本加载失败时的回退来源。
  /// 与降尺寸版本共用数据源默认空白海报拦截规则。
  func getPosterImageUrlOriginal(posterPath: String?) -> URL? {
    guard let posterPath, !isDefaultPlaceholderImageURL(posterPath) else { return nil }
    return configuredDisplayImageURL(posterPath)
  }

  /// 获取媒体背景图片 URL
  func getBackdropImageUrl(_ media: MediaInfo) -> URL? {
    return getBackdropImageUrl(backdropPath: media.backdrop_path)
  }

  func getBackdropImageUrl(backdropPath: String?) -> URL? {
    return configuredDisplayImageURL(backdropPath)
  }

  /// 获取下载 Card 中的背景图片
  func getDownloadItemBackdropImageUrl(_ media: DownloadingMediaInfo) -> URL? {
    return getBackdropImageUrl(backdropPath: media.image)
  }

  /// 获取媒体服务器播放项的海报
  func getMediaServerPosterImageURL(_ item: MediaServerPlayItem) -> URL? {
    return getMediaServerPosterImageURL(image: item.image, useCookies: item.use_cookies?.value)
  }

  /// - Parameter cardPosterPixelWidth: 卡片降采样后保留的像素宽度（见 `MediaCard.posterThumbnailMaxWidth`），
  ///   给了才请求缩略图。详情入口把同一个 URL 当冷加载全屏背景兜底，那条路径必须不传，否则大屏背景会被降成卡片尺寸。
  func getMediaServerPosterImageURL(
    image: String?, useCookies: Bool?, cardPosterPixelWidth: Int? = nil
  ) -> URL? {
    guard let path = image, !path.isEmpty else { return nil }
    if path.hasPrefix("/") { return localMediaArtworkURL(path) }
    guard let encodedUrl = encodeURIComponent(path)
    else {
      return nil
    }

    var urlString = "\(baseURL)/api/v1/system/img/0?imgurl=\(encodedUrl)"

    if useImageCache {
      urlString += "&cache=true"
    }

    if useCookies == true {
      urlString += "&use_cookies=true"
    }

    if let cardPosterPixelWidth, cardPosterPixelWidth > 0, mediaServerThumbnailSupported {
      urlString += "&maxWidth=\(min(cardPosterPixelWidth, MediaServerImageThumbnail.maximumWidth))"
    }

    return URL(string: urlString)
  }

  /// 获取季海报 URL，严格参照 Vue 逻辑
  func getSeasonPosterURL(posterPath: String?, mediaPosterPath: String?) -> URL? {
    let resolvedPath = posterPath?.trimmingCharacters(in: .whitespacesAndNewlines)
    let fallbackPath = mediaPosterPath?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let path = [resolvedPath, fallbackPath].compactMap({ $0 }).first(where: { !$0.isEmpty })
    else { return nil }

    if path.hasPrefix("/") {
      let domain = settings?.TMDB_IMAGE_DOMAIN ?? "image.tmdb.org"
      return configuredDisplayImageURL("https://\(domain)/t/p/w500\(path)")
    }
    return configuredDisplayImageURL(
      path.replacingOccurrences(of: "/t/p/original/", with: "/t/p/w500/")
    )
  }

  /// 获取人物图片 URL
  func getPersonImage(_ person: Person) -> URL? {
    return getPersonImageURL(
      source: person.source,
      profilePath: person.profile_path,
      avatar: person.avatar,
      images: person.images
    )
  }

  /// 获取 Staff 人员图片 URL
  func getStaffImageURL(_ person: Person) -> URL? {
    return getPersonImage(person)
  }

  func getPersonImageURL(
    source: String?, profilePath: String?, avatar: PersonAvatar?, images: BangumiImages?
  ) -> URL? {
    let url: String
    switch source {
    case "themoviedb":
      guard let profilePath else { return nil }
      let domain = settings?.TMDB_IMAGE_DOMAIN ?? "image.tmdb.org"
      url = "https://\(domain)/t/p/w600_and_h900_bestv2\(profilePath)"
    case "douban":
      guard let avatarURL = avatar?.urlValue else { return nil }
      url = avatarURL
    case "bangumi":
      guard let image = images?.medium else { return nil }
      url = image
    case "anilist":
      // AniList 媒体详情的内嵌 directors/actors 使用 avatar.large，
      // 而独立 credits/person 端点使用 images.large；两种结构都要兼容。
      guard let image = images?.large ?? images?.medium ?? avatar?.urlValue else { return nil }
      url = image
    default:
      return nil
    }

    guard !isDefaultPlaceholderImageURL(url) else { return nil }

    return configuredDisplayImageURL(url)
  }

  func isProtectedImageURL(_ url: URL) -> Bool {
    isProtectedMoviePilotImageURL(url, baseURL: baseURL)
  }

  /// 为 Top Shelf 下载可直接保存到共享缓存的原图。
  /// 认证只允许停留在发起时冻结的 MoviePilot 保护图片边界；跨边界重定向永久剥离凭据。
  func fetchTopShelfImageResource(
    at url: URL,
    maximumBytes: Int = 8_000_000,
    maximumPixels: Int = 40_000_000
  ) async throws -> TopShelfImageResource {
    let protected = isProtectedMoviePilotImageURL(url, baseURL: baseURL)
    return try await SessionOperation.$isBackground.withValue(true) {
      try await performMPRequest(authentication: protected ? .resourceCookie : .anonymous) {
        let lease = currentLease()
        try validate(lease)
        let vault = lease.runtime.cookieVault
        let resource = protected ? vault.request(for: url) : nil
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        if let resource {
          if let token = lease.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
          request.setValue(resource.header, forHTTPHeaderField: "Cookie")
        }
        let redirect = ImageRedirectDelegate(
          startedProtected: protected, baseURL: lease.baseURL, token: lease.token,
          cookieHeader: { vault.cookieHeader(for: $0) })
        do {
          let image = try await TopShelfImageLoader.downloadTopShelfImage(
            request: request, transport: lease.runtime.transport, redirectDelegate: redirect,
            maximumBytes: maximumBytes, maximumPixels: maximumPixels)
          try Task.checkCancellation()
          try validate(lease, receiving: .read)
          return image
        } catch {
          try Task.checkCancellation()
          guard isValid, !(error is CancellationError), (error as? URLError)?.code != .cancelled else {
            throw CancellationError()
          }
          if let resource, case TopShelfImageError.authenticationRejected(let status) = error {
            throw MPRequestRejection(status: status, failure: error, vault: vault, resource: resource)
          }
          if let imageError = error as? TopShelfImageError { throw imageError }
          throw APIError.networkError(error)
        }
      }
    }
  }

  /// 普通图片代理按完整地址共享缓存，成员专属图片的展示身份随会话实例隔离。
  func imageSource(for url: URL) -> Source {
    if url.isFileURL {
      return .provider(LocalFileImageDataProvider(fileURL: url))
    }
    if isLocalMediaArtwork(url) {
      return .network(KF.ImageResource(downloadURL: url, cacheKey: "\(session.instanceID)|\(url.absoluteString)"))
    }
    return .network(KF.ImageResource(downloadURL: url))
  }

  func imageOptions(for url: URL) -> KingfisherOptionsInfo {
    guard let handler = imageRedirectHandler(for: url) else { return [] }
    var options: KingfisherOptionsInfo = [.downloader(runtime.imageDownloader), .redirectHandler(handler)]
    if isLocalMediaArtwork(url) {
      options += [.forceRefresh, .cacheMemoryOnly, TransientDecodedImage.skipMemoryCache]
    }
    return options
  }

  /// 受保护图片的跳转状态（一次下载一份）；公开图片不带凭据，不需要。
  func protectedImageRedirectTracker(for url: URL) -> ImageRedirectDelegate? {
    guard isProtectedImageURL(url) else { return nil }
    return ImageRedirectDelegate(
      startedProtected: true, baseURL: baseURL,
      cookieHeader: { [vault = runtime.cookieVault] target in vault.cookieHeader(for: target) }
    )
  }

  /// 公开图片由 Kingfisher 自己的临时会话处理站点 Cookie，不经过 MoviePilot 的凭据过滤。
  func imageRedirectHandler(for url: URL) -> ProtectedImageRedirectHandler? {
    guard isProtectedImageURL(url) else { return nil }
    return runtime.imageRedirectCoordinator.handler(background: SessionOperation.challengeTrigger == .backgroundChallenge)
  }

  func imageDownloader(for url: URL) -> ImageDownloader? {
    isProtectedImageURL(url) ? runtime.imageDownloader : nil
  }

  /// 预热使用独立传输，在创建任务时取一次 Cookie。正式下载由 ProtectedImageDownloader 逐次取得。
  func imageRequestModifier(for url: URL) -> ProtectedImageRequestModifier? {
    guard isProtectedImageURL(url) else { return nil }
    return ProtectedImageRequestModifier(vault: runtime.cookieVault)
  }

  private func effectivePort(_ components: URLComponents) -> Int? {
    if let port = components.port { return port }
    return components.scheme?.lowercased() == "https" ? 443 : 80
  }
}

/// 新增自定义过滤规则请求体；对应后端 `CustomFilterRuleCreateRequest`。
private struct CustomRuleCreateBody: Encodable {
  let rule_id: String
  let name: String
  let include: String?
  let seeders: String?
}

private struct WidgetIdentity: Decodable {
  let owner: String
}

// MARK: - 归属核对与写入准备

extension APIService {
  /// 基础配置使用单独的匿名传输，既不带 Bearer，也不接受浏览会话的 Cookie。
  private func readBaseSettings(baseURL: String) async throws -> GlobalSettings {
    let anonymous = APIServiceSessionRuntime(baseURL: baseURL, configuration: sessionConfiguration)
    defer { anonymous.cancel() }
    let lease = APIServiceSessionLease(
      credentialID: session.credentialID, baseURL: baseURL, token: nil, runtime: anonymous)
    let data = try await performRequest(
      endpoint: "/system/global?token=moviepilot", semantics: .read, body: nil, timeoutInterval: 5,
      lease: lease, requireCurrentLease: false).bodyWithoutRecovery()
    return try decodeOrUnwrapSync(from: data)
  }

  private func loadBaseSettings(using lease: APIServiceSessionLease) async throws -> GlobalSettings {
    guard isValid, runtime === lease.runtime else { throw CancellationError() }
    try Task.checkCancellation()
    if let baseRead { return try await baseRead.value() }
    if backendVersion.confirmed == nil, !authRecovery.canReadBaseSettings {
      throw VerificationThrottled()
    }
    let attempt = SharedAttempt<GlobalSettings> { [self] id in
      defer { if baseRead?.id == id { baseRead = nil } }
      return try await readBaseSettings(baseURL: lease.baseURL)
    }
    baseRead = attempt
    return try await attempt.value()
  }

  /// 本地仍在冷却，没有发出新的 HTTP 请求。
  private struct VerificationThrottled: Error {}

  /// 写入还没发出。换票失败的原因可能来自登录接口，不能当作这次写入的回执。
  private func renewalFailureBeforeSending(_ error: Error) throws -> Error {
    try Task.checkCancellation()
    guard isValid, !(error is CancellationError) else { throw CancellationError() }
    let cause = (error as? AuthenticationRecoveryFailure)?.underlying ?? error
    return Self.verificationFailure(cause) ?? AuthenticationRecoveryFailure(underlying: cause)
  }

  private static func verificationFailure(_ error: Error) -> VerificationFailure? {
    if error is VerificationThrottled { return .init(reason: .throttled, underlying: error) }
    return VerificationFailure(error)
  }

  nonisolated static func retryDate(_ response: HTTPURLResponse) -> Date? {
    guard let header = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
    if let seconds = TimeInterval(header), seconds.isFinite {
      return Date().addingTimeInterval(max(seconds, 0))
    }
    let date = DateFormatter()
    date.locale = Locale(identifier: "en_US_POSIX")
    date.timeZone = TimeZone(secondsFromGMT: 0)
    date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
    return date.date(from: header)
  }

  private func readOwner(
    using lease: APIServiceSessionLease, previous: AccountCheck?, candidate: Bool
  ) async -> (OwnerEvidence, Date?) {
    if let previous {
      // 只复用有效的 owner。曾被拒绝的接口在版本补读或回前台时可能已经恢复。
      switch previous.owner {
      case .owner: return (previous.owner, nil)
      case .denied, .malformed, .unavailable: break
      }
    }
    do {
      let request = try buildRequest(
        endpoint: "/widget/context", semantics: .read, body: nil, timeoutInterval: 5, lease: lease)
      if !candidate && (!isValid || runtime !== lease.runtime) { throw CancellationError() }
      let (data, response) = try await send(
        request, lease: lease, requireCurrentLease: !candidate, semantics: .read)
      guard let http = response as? HTTPURLResponse else { return (.unavailable, nil) }
      if let url = http.url { lease.runtime.cookieVault.update(from: http, for: url) }
      switch http.statusCode {
      case 401, 403, 404: return (.denied(http.statusCode), nil)
      case 200:
        guard let context = try? JSONDecoder().decode(ApiResponse<WidgetIdentity>.self, from: data),
          context.success == true, let owner = context.data?.owner, AccountOwner.isValid(owner)
        else { return (.malformed, nil) }
        return (.owner(owner), nil)
      default:
        let failure = Self.httpError(http, payload: nil)
        return failure.isTemporary ? (.unavailable, failure.retryAfter) : (.malformed, nil)
      }
    } catch {
      return (.unavailable, nil)
    }
  }

  private func readAccount(
    using lease: APIServiceSessionLease, previous: AccountCheck?, candidate: Bool = false,
    needsOwner: Bool = true
  ) async -> AccountCheck {
    async let owner: (OwnerEvidence, Date?) = needsOwner
      ? readOwner(using: lease, previous: previous, candidate: candidate) : (.unavailable, nil)
    var basic: GlobalSettings?
    var throttle: Date?
    var failure: VerificationFailure?
    let reuse = !candidate && previous != nil && backendVersion.confirmed != nil
    do {
      if reuse {
        basic = baseSettings ?? GlobalSettings(BACKEND_VERSION: backendVersion.confirmed?.description)
      } else if candidate {
        basic = try await readBaseSettings(baseURL: lease.baseURL)
      } else {
        basic = try await loadBaseSettings(using: lease)
      }
    } catch {
      throttle = (error as? APIError)?.retryAfter
      failure = Self.verificationFailure(error)
    }
    let result = await owner
    return AccountCheck(owner: result.0, settings: basic, publishesSettings: !reuse, versionFailure: failure,
      retryAfter: [throttle, result.1].compactMap { $0 }.max())
  }

  typealias VerificationTrigger = AuthRecovery.Trigger

  func verifyAccount(_ trigger: VerificationTrigger = .write) async {
    if trigger == .foreground { activeAdminProxy?.resumeIfStarted() }
    _ = try? await authRecovery.run(trigger)
  }

  var hasVerifiedUser: Bool {
    session.ownership.credentialRejected != true && (session.canMaintainAccount || evidence?.authenticated == true)
  }

  private func shouldReadOwner(_ trigger: VerificationTrigger) -> Bool {
    if trigger == .startup || (backgroundLogin != nil && trigger == .foreground) || !session.canMaintainAccount { return true }
    // 明确被拒的接口随版本补读重查。已知支持时只在回前台补查，切换 Tab 不反复探测。
    guard case .denied = evidence?.owner else { return false }
    return backendVersion.confirmed == nil
      || (trigger == .foreground && backendVersion.confirmedSupports(OwnerEvidence.minimumBackendVersion))
  }

  func shouldCheckAccount(_ trigger: VerificationTrigger) -> Bool {
    needsVerification || shouldReadOwner(trigger)
  }

  struct AccountLookup {
    var check: AccountCheck
    let settingsID: UUID
    let neededOwnership: Bool
  }

  func checkAccount(_ trigger: VerificationTrigger, credential: UUID) async -> AccountLookup? {
    guard isValid, session.credentialID == credential, !Task.isCancelled else { return nil }
    let settingsID = settingsAttempt
    let recheck = trigger == .startup || (backgroundLogin != nil && trigger == .foreground)
    let needsOwnership = recheck || !session.canMaintainAccount
    let result = await readAccount(using: currentLease(), previous: recheck ? nil : evidence,
      needsOwner: shouldReadOwner(trigger))
    return AccountLookup(check: result, settingsID: settingsID, neededOwnership: needsOwnership)
  }

  func publishVerification(
    _ lookup: AccountLookup?, user: Token?, authenticationFailure: Error?, credential: UUID
  ) throws {
    guard let sessionManager = authenticationOwner else { throw CancellationError() }
    guard let lookup else {
      if let user {
        try sessionManager.acceptProbe(from: self, credential: credential, user: user, check: nil)
        if isValid, session.credentialID == credential, needsVerification {
          if evidence == nil { evidence = AccountCheck(owner: .unavailable) }
          evidence?.authenticationFailure = nil
        }
      }
      return
    }
    var result = lookup.check
    if settingsAttempt != lookup.settingsID || !result.publishesSettings {
      result.settings = backendVersion.confirmed.map { baseSettings ?? GlobalSettings(BACKEND_VERSION: $0.description) }
      result.publishesSettings = false
      result.versionFailure = versionFailure
    }
    result.authenticationFailure = authenticationFailure
    // 只拿到版本时仍走独立设置刷新，跨过支持 owner 的版本边界必须先重新核对。
    if !lookup.neededOwnership && result.owner == .unavailable {
      if let user { try sessionManager.acceptProbe(from: self, credential: credential, user: user, check: nil) }
      if result.publishesSettings {
        try sessionManager.acceptBaseSettings(result.settings, from: self, credential: credential,
          failure: result.versionFailure)
      }
      authRecovery.receivedCheck(retryAfter: result.retryAfter)
      return
    }
    try sessionManager.acceptProbe(from: self, credential: credential, user: user, check: result)
  }

  func resumeAccountWork() {
    guard isValid, token != nil else { return }
    if backgroundLogin != nil {
      authRecovery.schedule()
      return
    }
    accountData.flushSkippedPlaybackChoicesIfAllowed()
    // 旧设备级字幕样式只在归属核实后允许迁入；主动读一次设置，已经打开的设置页才拿得到变更通知。
    _ = TrackMemoryStore(accountData: accountData).settings
    authRecovery.schedule()
    if !needsVerification { activeSessionScope?.episodeTrial.resumeIfVerified() }
  }

  /// 查重、范围确认和提交共享同一次补核。进入业务检查后，一旦再次待核对就停止，
  /// 不在最后一次目标检查和实际发送之间插入新一轮等待，也不自动重跑业务闭包。
  func withVerifiedMutation<Result>(
    requiring requirement: MutationRequirement = .fixed,
    from version: BackendVersion? = nil,
    _ operation: @MainActor () async throws -> Result
  ) async throws -> Result {
    let original = version ?? SessionOperation.verifiedMutation?.version ?? backendVersion
    try await prepareMutation(requiring: requirement, from: original)
    // 在补核结束后绑定凭据。后续核对读到的目标只对这份凭据有效。
    let verified = VerifiedMutation(
      snapshot: sessionSnapshot(), credentialID: session.credentialID, version: backendVersion, requirement: requirement)
    return try await SessionOperation.$verifiedMutation.withValue(verified, operation: operation)
  }

  func prepareMutation(
    requiring requirement: MutationRequirement = .fixed, from version: BackendVersion? = nil
  ) async throws {
    try Task.checkCancellation()
    guard isValid else { throw CancellationError() }
    let verified = SessionOperation.verifiedMutation
    let originalVersion = version ?? verified?.version ?? backendVersion
    let original = session.account
    if let verified {
      try validateSessionSnapshot(verified.snapshot)
      guard verified.credentialID == session.credentialID else { throw OwnershipUnconfirmed.credentialChanged }
      try verified.requirement.validate(from: verified.version, to: backendVersion, user: currentUser)
    } else if !SessionOperation.isBackground {
      // 只等已经开始的换票。失败时本次操作到此结束，不继续等待后台重试。
      if authRecovery.isRenewing {
        do {
          _ = try await authRecovery.waitForRenewal()
        } catch {
          throw try renewalFailureBeforeSending(error)
        }
      } else {
        if session.canMaintainAccount, authRecovery.isIdle {
          // 闲置期间令牌可能过期，或因 MP 重启失效。先确认一次登录，被拒就换票后照常发送。
          do {
            try await authRecovery.run(.write)
          } catch {
            // 临时探测失败不拦写入。明确的跳转配置错误应在发送前报告。
            if session.ownership.credentialRejected == true || error is CancellationError || !isValid
              || (error as? APIError)?.configurationFailure != nil {
              throw try renewalFailureBeforeSending(error)
            }
          }
        } else if !session.canMaintainAccount || (requirement.requiresVersion(for: currentUser)
          && backendVersion.confirmed == nil) {
          let credential = session.credentialID
          await verifyAccount()
          guard isValid else { throw CancellationError() }
          guard credential == session.credentialID else { throw OwnershipUnconfirmed.credentialChanged }
        }
      }
      try Task.checkCancellation()
      guard isValid else { throw CancellationError() }
    }
    guard session.canMaintainAccount else { throw OwnershipUnconfirmed.pending }
    guard let original else { throw OwnershipUnconfirmed.firstVerified }
    guard session.account == original else { throw OwnershipUnconfirmed.pending }
    if requirement.requiresVersion(for: currentUser), backendVersion.confirmed == nil, let versionFailure {
      throw versionFailure
    }
    try requirement.validate(from: originalVersion, to: backendVersion, user: currentUser)
    if (verified?.requirement == .episodeTrial || requirement == .episodeTrial), !canRequestSuperUserEndpoints {
      guard playbackAvailability.isEnabled(), adminSessionProxy?.isReady == true else {
        throw APIError.requestRejected("试看需要应用内播放和可用的同服管理员登录")
      }
    }
  }
}
