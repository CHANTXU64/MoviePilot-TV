import Combine
import Foundation

/// 默认站点在发起搜索时读取，只有聚合搜索来源需要通知已打开的页面。
struct SearchDefaultsChange {
  let profileKey: String
  let defaultMediaSearchSource: MediaSearchSource?

  @MainActor
  static func post(apiService: APIService) {
    guard let profileKey = apiService.profileKey else { return }
    NotificationCenter.default.post(
      name: .searchDefaultsDidChange,
      object: SearchDefaultsChange(
        profileKey: profileKey,
        defaultMediaSearchSource: SystemViewModel.currentDefaultMediaSearchSource(
          apiService: apiService
        )
      )
    )
  }
}

/// 手动刷新登录凭据的结果。成功记下完成时刻让行内能显示相对时间；
/// 失败只保留可操作的短原因，完整错误走日志。
enum CredentialRefreshOutcome: Equatable {
  case succeeded(finishedAt: Date)
  case failed(CredentialRefreshFailure)
}

/// 刷新失败时用户能据以行动的几种原因。
///
/// 刻意不直接透传 `error.localizedDescription`：网络层的原始描述会很长，
/// 在 tvOS 一行里看不全，而且多数情况说的是“底层怎么了”，不是“你该怎么办”。
enum CredentialRefreshFailure: Equatable {
  /// 连不上、断网、DNS 失败等。可重试。
  case unreachable
  /// 拿到连接但超时。可重试。
  case timedOut
  /// 服务器返回 5xx / 网关错误。可重试。
  case serverUnavailable
  /// 服务端明确拒绝（业务 4xx 等）。状态可能随时间变化，例如限频过后可以再试。
  /// 存完整文案：行内按宽度截短，左侧预览栏和 VoiceOver 要能读到全文。
  case rejected(String)
  /// 服务端限流（429）。重试有意义，但要等过了限流窗口。
  case rateLimited
  /// 用户名或密码被拒。重试同样的凭据没用，要去登录页。
  case credentialsRejected
  case mfaRequired
  /// 本机没有可用的用户名或密码：没保存，或保存的内容无法编码进登录请求。
  case noStoredCredentials
  /// 本地还有凭据，但服务端已不接受这个会话（token 失效、认证挑战未通过）。
  case sessionExpired
  /// 配置类失败：地址无效、服务器返回的内容不是登录结果、代理或地址配置挡住了登录请求。
  /// 同一个按钮再按一次不会得到不同结果，不能提示重试。
  case unretryable(String)
  /// 服务器把请求重定向到了配置地址之外，本地拒绝跟随。行内只写「跳转被拒绝」，
  /// 完整原因（含该填的地址）放左侧预览栏：那一栏放得下，行内会被中间截断。
  case redirectRefused(String)

  /// 行内的服务端文案最多保留几个字。按钮行宽 780，左边是固定标题，右边还有失败图标和
  /// 「 · 按下重试」，再长就会被中间截断，出现两个省略号。
  private static let inlineMessageLimit = 8

  /// 行内展示的短原因。控制在几个字内：前面由状态图标表达「刷新失败」，后面紧跟下一步。
  var shortText: String {
    switch self {
    case .rejected(let message):
      return message.count <= Self.inlineMessageLimit
        ? message : String(message.prefix(Self.inlineMessageLimit)) + "…"
    case .redirectRefused:
      return "跳转被拒绝"
    default:
      return reasonText
    }
  }

  /// 完整原因，给左侧预览栏和 VoiceOver 用；服务端文案和跳转被拒的完整说明会比 `shortText` 长。
  var reasonText: String {
    switch self {
    case .unreachable:
      return "无法连接服务器"
    case .timedOut:
      return "连接超时"
    case .serverUnavailable:
      return "服务器暂不可用"
    case .credentialsRejected:
      return "用户名或密码错误"
    case .mfaRequired:
      return "账号已开启 MFA"
    case .noStoredCredentials:
      return "没有可用的凭据"
    case .sessionExpired:
      return "登录已失效"
    case .rateLimited:
      return "请求频繁"
    case .rejected(let message), .unretryable(let message), .redirectRefused(let message):
      return message
    }
  }

  /// 用户界面和 VoiceOver 在原因后还要接下一步，服务端文案可能已有句末标点。
  var reasonSentence: String {
    let text = reasonText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let last = text.last, !"。！？.!?".contains(last) else { return text }
    return text + "。"
  }

  /// 原地重试是否有意义。按原因判定，不按文案反推：
  /// 网络抖动、超时、网关错误和服务端此刻的拒绝会自己变化；
  /// 凭据、会话状态和本机就能判定的失败，再按同一个按钮只会得到同一个结果。
  var isRetryable: Bool {
    switch self {
    case .unreachable, .timedOut, .serverUnavailable, .rejected, .rateLimited:
      return true
    case .credentialsRejected, .mfaRequired, .noStoredCredentials, .sessionExpired, .unretryable,
      .redirectRefused:
      return false
    }
  }

  /// 失败后该让用户做什么。不可重试的失败不能挂「按下重试」，
  /// 否则用户会照着提示反复按同一个按钮、永远得到同一个失败。
  /// 限流要等窗口过去，地址/代理类问题只能改配置，两者都不该引导成「重新登录」。
  /// Apple TV 用遥控器按，文案说「按」，不说「点」。
  var recoveryText: String {
    switch self {
    case .rateLimited:
      return "稍后再试"
    case .credentialsRejected, .mfaRequired, .noStoredCredentials, .sessionExpired:
      return "请重新登录"
    case .unretryable, .redirectRefused:
      return "检查服务器或代理"
    case .unreachable, .timedOut, .serverUnavailable, .rejected:
      return "按下重试"
    }
  }

  init(error: Error) {
    guard let apiError = error as? APIError else {
      // 非 APIError 要先认解码失败：其他接口仍有直接 `JSONDecoder().decode` 的路径，
      // 200 但结构不对时抛的是裸 `DecodingError`，报成「无法连接服务器」会把人引向网络。
      if error is DecodingError {
        self = .unretryable("服务器返回异常")
        return
      }
      let nsError = error as NSError
      let isTimedOut = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
      self = isTimedOut ? .timedOut : .unreachable
      return
    }
    switch apiError {
    case .networkError(let underlying):
      let nsError = underlying as NSError
      let isTimedOut =
        nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
      self = isTimedOut ? .timedOut : .unreachable
    case .gatewayStatus:
      self = .serverUnavailable
    case .credentialsRejected:
      self = .credentialsRejected
    case .mfaUnsupported:
      self = .mfaRequired
    case .serverMessage(let message):
      // `serverMessage` 有多个来源：`serverMessageError` 写的是 "429: …"，也有的只有后端文案。
      // 先 trim 再解析状态码；判断类型靠状态码，不能靠首字符——后端业务文案可能以 5 开头（如「5 分钟内…」）。
      //
      // MoviePilot 登录接口自己只回 429（限流）和 401（密码错误 / 需要二次验证，已在 APIService 分类）。
      // 其余带状态码的 4xx（认不出文案的 401/403、404、405 等）来自反向代理、代理认证或地址配置，
      // 再按一次结果不变，引导去查服务器或代理；408 是代理等不到上游，按超时处理。
      // 状态码进日志，不在界面上显示。
      let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
      if let status = APIService.httpStatusCode(fromServerMessage: trimmed) {
        switch status {
        case 429:
          self = .rateLimited
        case 408:
          self = .timedOut
        case 500...599:
          self = .serverUnavailable
        default:
          self = .unretryable("服务器拒绝登录")
        }
      } else {
        // 没有状态码的业务文案（登录接口不会产生，保留给其他来源）。
        self = .rejected(trimmed.isEmpty ? "服务器拒绝登录" : trimmed)
      }
    case .credentialsUnavailable:
      self = .noStoredCredentials
    case .authenticationChallenge:
      // 认证挑战未通过：服务端不再接受这个会话，再按一次不会改变结论。
      self = .sessionExpired
    case .confirmedForbidden(_, let message):
      // token 已确认有效，业务 403 可能随权限变化；空白文案退回「无权访问」。
      self = .rejected(trimmedNonEmpty([message]) ?? "无权访问")
    case .unauthorized:
      // 语义是「登录已失效」，不是密码错，也不是本机缺凭据。
      self = .sessionExpired
    case .invalidURL:
      self = .unretryable("服务器地址无效")
    case .decodingError:
      self = .unretryable("服务器返回异常")
    case .untrustedRedirect(let refusal):
      // 地址被反向代理或子域映射跳到了别处：只能改服务器地址，重试和重新登录都不会变。
      self = .redirectRefused(APIError.untrustedRedirectText(refusal))
    case .backendVersionUnavailable:
      // 版本读取会随会话恢复重试，保留可重试语义。
      self = .rejected("MoviePilot 版本未知")
    case .unknown:
      // `login()` 只在保存的用户名或密码无法编码进登录请求时抛 `unknown`：
      // 问题在凭据本身，和服务器、代理无关，重新输入才能解决。
      self = .noStoredCredentials
    }
  }

  /// 聚焦这一行时左侧预览栏说明里的下一步，也是 VoiceOver 的提示。
  /// 只写动作，不重复 `shortText`：预览文案是「原因。动作」拼起来的，这里再复述一遍就重复了。
  var guidance: String {
    switch self {
    case .unreachable:
      return "确认 Apple TV 能访问服务器地址后，再按一下这一行重试。"
    case .timedOut:
      return "服务器没有在超时前响应，确认网络或反向代理后，再按一下这一行重试。"
    case .serverUnavailable:
      return "MoviePilot 或网关暂时不可用，稍后再按一下这一行重试。"
    case .rejected:
      return "确认账号状态或服务器限制后，再按一下这一行重试。"
    case .rateLimited:
      return "MoviePilot 正在限流，等几分钟再按一下这一行。"
    case .credentialsRejected:
      return "保存的用户名或密码已不可用，退出登录后重新输入。"
    case .mfaRequired:
      return "当前账号开启了 MFA，TV 端无法自动续期，退出登录后重新登录。"
    case .noStoredCredentials:
      return "本机保存的用户名或密码无法使用，退出登录后重新输入。"
    case .sessionExpired:
      return "退出登录后重新登录。"
    case .redirectRefused:
      return "如需修改地址，请退出登录后在登录页修改。修好反向代理后，可在这里刷新登录凭据。"
    case .unretryable:
      return "再按一次不会改变结果，请检查服务器地址或反向代理配置。"
    }
  }
}

@MainActor
class SystemViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  enum StorageMechanism {
    case keychain
    case userDefaults
    case none
  }

  @Published var storageMechanism: StorageMechanism = .none
  @Published var storageDescription: String = "正在检查…"

  @Published var isRefreshing: Bool = false

  /// 手动刷新凭据的终态。进行中由 `isRefreshing` 表达，这里只存“刷新过了，结果如何”。
  /// 存结构而不是已渲染的字符串：成功态要随时间变成“3 分钟前”，失败态要能单独换文案和重试。
  @Published var refreshOutcome: CredentialRefreshOutcome? = nil

  /// 失败时的行内文案：只有「原因 · 下一步」。
  /// 「刷新失败」由行内的状态图标表达，不再占一行文字；进行中或没有终态时返回 nil。
  var refreshFailureText: String? {
    guard !isRefreshing, case .failed(let failure) = refreshOutcome else { return nil }
    return "\(failure.shortText) · \(failure.recoveryText)"
  }

  /// 设置页「刷新登录凭据」这一行右侧的状态文案；nil 表示不附带文案（空白或仅转圈）。
  ///
  /// `now` 由视图传入并随 `TimelineView` 推进，相对时间才不会停在刷新那一刻。
  /// 进行中返回 nil：行内只留转圈和「正在刷新…」，避免旧结果文案互相盖住。
  func refreshOutcomeText(at now: Date) -> String? {
    guard !isRefreshing else { return nil }
    switch refreshOutcome {
    case .succeeded(let finishedAt):
      return "已刷新 · \(Self.refreshRelativeTime(from: finishedAt, to: now))"
    case .failed:
      return refreshFailureText
    case nil:
      return nil
    }
  }

  /// 相对时间只用“多久以前”这一种说法，不混入绝对时间；超过一天交给系统按天表达。
  private static func refreshRelativeTime(from date: Date, to now: Date) -> String {
    let elapsed = now.timeIntervalSince(date)
    // 刚刷完的一瞬间说“刚刚”，比“0 秒前”自然；时钟回拨时也落在这里，不出现负数。
    guard elapsed >= 60 else { return "刚刚" }
    return relativeDateFormatter.localizedString(for: date, relativeTo: now)
  }

  private static let relativeDateFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.unitsStyle = .full
    return formatter
  }()

  // MARK: - 系统信息
  @Published var serverURL: String = ""
  @Published var username: String = ""
  @Published var backendVersion: String? = nil
  private let apiService: APIService
  private let appUpdateService: AppUpdateService
  private let manifestService: CompatibilityManifestService
  private var cancellables = Set<AnyCancellable>()

  /// 最近一次已知的会话代际，用来判断 `$session` 变化是否换了一个会话。
  private var lastSessionEpoch: UInt64?

  var appVersion: String {
    AppVersionInfo.currentAppVersion()
  }

  var latestCompatibleMoviePilotVersion: String {
    displayCompatibilityRegistry.latestVersion.description
  }

  // MARK: - 设置页版本状态

  /// GitHub 上最新发布的版本号；是否提示在显示时再和当前版本比较。
  @Published private(set) var latestAppReleaseTag: String? = nil

  /// 远端兼容清单给本机 TV 版本段登记的全部精确版本；空表示沿用内置登记表。
  @Published private(set) var remoteCompatibleMoviePilotVersions: [MoviePilotVersion] = []

  /// 展示用登记表：在内置登记表上追加远端已验证的新版本。
  /// 功能可用性、已知缺陷门禁和“版本过低”弹窗仍只看 `BackendCompatibilityRegistry.current`。
  var displayCompatibilityRegistry: BackendCompatibilityRegistry {
    CompatibilityManifest.displayRegistry(adding: remoteCompatibleMoviePilotVersions)
  }

  /// 设置页 Logo 下方的后端状态行；nil 表示不显示。
  var backendVersionStatusLine: String? {
    BackendVersionStatusText.line(for: backendVersion, registry: displayCompatibilityRegistry)
  }

  /// 已发布的最新版本比当前 App 新时才返回版本号。
  var availableAppUpdateVersion: String? {
    AppUpdatePolicy.updateVersion(
      latestTag: latestAppReleaseTag,
      currentVersion: appVersion
    )
  }

  /// 设置页 Logo 下方最多两行：后端一行，App 更新一行；都没事时不显示。
  var versionStatusLines: [String] {
    [
      backendVersionStatusLine,
      availableAppUpdateVersion.map { "有新版本 \($0)，可前往 GitHub 下载" },
    ].compactMap { $0 }
  }

  /// 进入设置页或在设置页回到前台时检查。节流由 `AppUpdateService` 负责，失败静默。
  func checkAppUpdateIfNeeded() async {
    let tag = await appUpdateService.refreshIfNeeded()
    guard !Task.isCancelled, latestAppReleaseTag != tag else { return }
    latestAppReleaseTag = tag
  }

  /// 进入设置页时刷新远端兼容清单；失败时沿用上次成功结果，没有缓存才用内置登记表。
  func checkCompatibilityManifestIfNeeded() async {
    let versions = await manifestService.refreshIfNeeded(appVersion: appVersion)
    guard !Task.isCancelled, versions != remoteCompatibleMoviePilotVersions else { return }
    remoteCompatibleMoviePilotVersions = versions
  }

  // MARK: - 详情页设置

  private static let defaultOpenTMDBDetailKey = "defaultOpenTMDBDetail"
  private static let preloadTMDBDetailsKey = "preloadTMDBDetails"
  private static let doubanCommentsInDetailKey = "detailDoubanComments"
  private static let doubanRecommendationsInDetailKey = "detailDoubanRecommendations"
  private static let autoSearchNewSubscriptionsKey = "autoSearchNewSubscriptions"

  /// 打开豆瓣/Bangumi/AniList 条目时是否先识别 TMDB 并打开 TMDB 详情页；识别不到或超过等待时间再打开原来源详情页。
  /// 只在后端共享映射与按需识别/上报 API 可用（v3.2.9 起且版本可解析）时显示和生效。默认开启。
  @Published var defaultOpenTMDBDetail: Bool = true {
    didSet {
      UserDefaults.standard.set(defaultOpenTMDBDetail, forKey: Self.defaultOpenTMDBDetailKey)
    }
  }

  /// 是否在豆瓣/Bangumi 详情识别完成后预加载对应 TMDB 详情。默认开启。
  @Published var preloadTMDBDetails: Bool = true {
    didSet {
      UserDefaults.standard.set(preloadTMDBDetails, forKey: Self.preloadTMDBDetailsKey)
    }
  }

  /// 详情页是否显示豆瓣短评/影评。默认开启。
  @Published var doubanCommentsInDetail: Bool = true {
    didSet {
      UserDefaults.standard.set(doubanCommentsInDetail, forKey: Self.doubanCommentsInDetailKey)
      NotificationCenter.default.post(name: .detailDoubanPreferencesDidChange, object: nil)
    }
  }

  /// 详情页是否显示豆瓣推荐（放在「TMDB推荐」行上面）。默认开启。
  @Published var doubanRecommendationsInDetail: Bool = true {
    didSet {
      UserDefaults.standard.set(
        doubanRecommendationsInDetail, forKey: Self.doubanRecommendationsInDetailKey)
      NotificationCenter.default.post(name: .detailDoubanPreferencesDidChange, object: nil)
    }
  }

  /// 新增订阅保存后是否立即触发一次手动搜索。默认开启，保持现有 TV 行为。
  @Published var autoSearchNewSubscriptions: Bool = true {
    didSet {
      UserDefaults.standard.set(autoSearchNewSubscriptions, forKey: Self.autoSearchNewSubscriptionsKey)
    }
  }

  /// 应用内播放开关，默认开；后端低于 v3.2.6 时设置页不让打开，入口也不显示（见 `InAppPlaybackAvailability`）。
  @Published var inAppPlaybackEnabled: Bool = true {
    didSet { PlaybackPreferences.setInAppPlaybackEnabled(inAppPlaybackEnabled) }
  }

  /// 1080p 上采样到显示尺寸。引擎为此把会话切到软件解码路径（GPU 每帧多几毫秒），默认关。
  @Published var upscalesFullHDVideo: Bool = PlaybackPreferences.upscalesFullHDVideo {
    didSet { PlaybackPreferences.setUpscalesFullHDVideo(upscalesFullHDVideo) }
  }

  /// 要转码的蓝光音轨（TrueHD、DTS-HD 等）用无损多声道输出，默认关（见 `PlaybackPreferences.losslessSurroundAudio`）。
  @Published var losslessSurroundAudio: Bool = PlaybackPreferences.losslessSurroundAudio {
    didSet { PlaybackPreferences.setLosslessSurroundAudio(losslessSurroundAudio) }
  }

  @Published private(set) var trackSettings = TrackSettings()
  private var trackProfile: String?

  func setTrackSetting<Value>(_ path: WritableKeyPath<TrackSettings, Value>, to value: Value) {
    guard let trackProfile, trackProfile == apiService.profileKey else { return }
    trackSettings[keyPath: path] = value
    TrackMemoryStore(profile: trackProfile).settings = trackSettings
  }

  enum PlaybackMemory: String {
    case tracks = "清除选轨记忆"
    case versions = "清除选版记忆"
  }

  func clearPlaybackMemory(_ memory: PlaybackMemory, for snapshot: APIServiceSessionSnapshot) {
    guard apiService.isSessionUnchanged(from: snapshot), let trackProfile, trackProfile == apiService.profileKey else { return }
    switch memory {
    case .tracks: TrackMemoryStore(profile: trackProfile).clear()
    case .versions: PlaybackVersionStore(profile: trackProfile).clear()
    }
  }

  private func reloadTrackSettings() {
    reloadTrackSettings(profile: apiService.profileKey)
  }

  private func reloadTrackSettings(profile: String?) {
    trackProfile = profile
    trackSettings = TrackMemoryStore(profile: profile).settings
  }

  /// 后端版本是否支持应用内播放。
  var backendSupportsInAppPlayback: Bool {
    InAppPlaybackAvailability.supports(backendVersion: apiService.settings?.BACKEND_VERSION)
  }

  /// 「播放」设置页的行。
  enum PlaybackSettingRow: Equatable {
    /// 后端版本不够：说明版本要求，按下重新读取后端版本（升级后不用重启 App）。
    case versionRequirement
    case inAppPlayback
    /// 1080p 上采样到显示尺寸。只在应用内播放可用时才列出：它只作用于应用内播放器。
    case upscalesFullHDVideo
    /// 无损环绕声。同样只作用于应用内播放器。
    case losslessSurroundAudio
    case audioLanguage, subtitleLanguage, subtitleMode, clearTrackMemory, clearVersionMemory
  }

  var playbackSettingRows: [PlaybackSettingRow] {
    Self.playbackSettingRows(
      backendVersion: apiService.settings?.BACKEND_VERSION, inAppPlaybackEnabled: inAppPlaybackEnabled)
  }

  /// 后端低于 v3.2.6 时只有版本说明，开关打不开；开关关着时，「1080p 上采样」「无损环绕声」都不显示
  /// ——它们都只作用于应用内播放器，功能没启用时摆出来没有意义。
  static func playbackSettingRows(backendVersion: String?, inAppPlaybackEnabled: Bool) -> [PlaybackSettingRow] {
    guard InAppPlaybackAvailability.supports(backendVersion: backendVersion) else { return [.versionRequirement] }
    guard inAppPlaybackEnabled else { return [.inAppPlayback] }
    return [
      .inAppPlayback, .upscalesFullHDVideo, .losslessSurroundAudio,
      .audioLanguage, .subtitleLanguage, .subtitleMode, .clearTrackMemory, .clearVersionMemory,
    ]
  }

  @Published private(set) var isCheckingBackendVersion = false
  /// 上一次重新检查版本没有读到结果（请求失败），和“版本确实过低”区分开显示。
  @Published private(set) var backendVersionCheckFailed = false

  /// 重新读取后端版本：后端升级到支持的版本后，回到这里按一下就能设置应用内播放；「MoviePilot 版本」那一行也跟着更新。
  func recheckBackendVersion() async {
    guard !isCheckingBackendVersion else { return }
    isCheckingBackendVersion = true
    backendVersionCheckFailed = false
    defer { isCheckingBackendVersion = false }
    let sessionSnapshot = apiService.sessionSnapshot()
    do {
      let settings = try await apiService.fetchSettings()
      guard apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
      // 与 `$settings` 订阅同一规则：读到设置但版本号为空时清空，不保留旧版本。
      backendVersion = normalizedBackendVersion(settings.BACKEND_VERSION)
    } catch {
      guard !(error is CancellationError), apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
      Logger.warning("重新读取后端版本失败: \(error.localizedDescription)")
      backendVersionCheckFailed = true
    }
  }

  /// 进入「播放」设置页时重读。
  func reloadPlaybackSettings() {
    reloadTrackSettings()
    let enabled = PlaybackPreferences.isInAppPlaybackEnabled
    if inAppPlaybackEnabled != enabled { inAppPlaybackEnabled = enabled }
    let upscales = PlaybackPreferences.upscalesFullHDVideo
    if upscalesFullHDVideo != upscales { upscalesFullHDVideo = upscales }
    let lossless = PlaybackPreferences.losslessSurroundAudio
    if losslessSurroundAudio != lossless { losslessSurroundAudio = lossless }
  }

  // MARK: - 站点设置
  @Published var availableSites: [Site] = []
  @Published var isLoadingSites: Bool = false
  @Published private(set) var hasLoadedSites: Bool = false
  /// 是否拿到了权威搜索站点域（/site/）。降级为订阅域（/site/rss）时不能用来裁剪默认搜索站点（F-210）。
  @Published private(set) var loadedSitesAuthoritative: Bool = false
  @Published private(set) var siteLoadError: String?

  /// 资源搜索默认站点（绑定服务器 + 稳定用户 ID）
  var defaultSearchSites: Set<Int> {
    get { storedSiteIDs(prefix: "defaultSearchSites") }
    set { updateStoredSiteIDs(newValue, prefix: "defaultSearchSites") }
  }

  /// 字幕搜索默认站点。和资源搜索分开保存，避免资源站点把字幕搜索带空。
  var defaultSubtitleSearchSites: Set<Int> {
    get { storedSiteIDs(prefix: "defaultSubtitleSearchSites") }
    set { updateStoredSiteIDs(newValue, prefix: "defaultSubtitleSearchSites") }
  }

  /// 聚合搜索默认来源（绑定服务器 + 稳定用户 ID）；nil 表示沿用后端设置。
  var defaultMediaSearchSource: MediaSearchSource? {
    get {
      guard let key = defaultMediaSearchSourceUserDefaultsKey else { return nil }
      return UserDefaults.standard.string(forKey: key)
        .flatMap(MediaSearchSource.init(rawValue:))
    }
    set {
      guard let key = defaultMediaSearchSourceUserDefaultsKey else { return }
      if let newValue {
        UserDefaults.standard.set(newValue.rawValue, forKey: key)
      } else {
        UserDefaults.standard.removeObject(forKey: key)
      }
      objectWillChange.send()
      SearchDefaultsChange.post(apiService: apiService)
    }
  }

  // MARK: - 自定义过滤规则
  @Published var customFilterRules: [CustomRule] = []
  @Published var isLoadingRules: Bool = false
  /// 规则加载失败标记（成功空视为有效结果；失败保留旧数组并置位）
  @Published var rulesLoadFailed = false

  /// 当前选中的硬过滤规则 ID（绑定服务器 + 稳定用户 ID）
  var selectedHardFilterRuleId: String? {
    get {
      hardFilterRuleUserDefaultsKey.flatMap { UserDefaults.standard.string(forKey: $0) }
    }
    set {
      guard let key = hardFilterRuleUserDefaultsKey else { return }
      if let value = newValue {
        UserDefaults.standard.set(value, forKey: key)
      } else {
        UserDefaults.standard.removeObject(forKey: key)
      }
      objectWillChange.send()
    }
  }

  /// 当前选中的软过滤规则 ID（绑定服务器 + 稳定用户 ID）
  var selectedSoftFilterRuleId: String? {
    get {
      softFilterRuleUserDefaultsKey.flatMap { UserDefaults.standard.string(forKey: $0) }
    }
    set {
      guard let key = softFilterRuleUserDefaultsKey else { return }
      if let value = newValue {
        UserDefaults.standard.set(value, forKey: key)
      } else {
        UserDefaults.standard.removeObject(forKey: key)
      }
      objectWillChange.send()
    }
  }

  /// 当前选中的自定义硬过滤规则
  var selectedHardFilterRule: CustomRule? {
    guard let ruleId = selectedHardFilterRuleId else { return nil }
    return customFilterRules.first { $0.id == ruleId }
  }

  /// 当前选中的自定义软过滤规则
  var selectedSoftFilterRule: CustomRule? {
    guard let ruleId = selectedSoftFilterRuleId else { return nil }
    return customFilterRules.first { $0.id == ruleId }
  }

  /// 构建绑定服务器与稳定用户 ID 的 UserDefaults key，并一次性迁移旧的用户名键。
  private static func userDefaultsKey(
    _ prefix: String,
    apiService: APIService = .shared
  ) -> String? {
    let service = apiService
    guard let profileKey = service.profileKey else { return nil }
    let key = "\(prefix)_\(profileKey)"
    let defaults = UserDefaults.standard
    if defaults.object(forKey: key) == nil,
      let username = service.currentUser?.user_name,
      !username.isEmpty
    {
      let legacyKey = "\(prefix)_\(service.baseURL)_\(username)"
      if let legacyValue = defaults.object(forKey: legacyKey) {
        defaults.set(legacyValue, forKey: key)
        defaults.removeObject(forKey: legacyKey)
      }
    }
    return key
  }

  private var hardFilterRuleUserDefaultsKey: String? {
    Self.userDefaultsKey("selectedCustomFilterRuleId", apiService: apiService)
  }

  private var softFilterRuleUserDefaultsKey: String? {
    Self.userDefaultsKey("selectedSoftFilterRuleId", apiService: apiService)
  }

  private var defaultMediaSearchSourceUserDefaultsKey: String? {
    Self.userDefaultsKey("defaultMediaSearchSource", apiService: apiService)
  }

  init(
    apiService: APIService = .shared,
    appUpdateService: AppUpdateService = .shared,
    manifestService: CompatibilityManifestService = .shared
  ) {
    self.apiService = apiService
    self.appUpdateService = appUpdateService
    self.manifestService = manifestService
    latestAppReleaseTag = appUpdateService.cachedLatestTag
    remoteCompatibleMoviePilotVersions = manifestService.cachedVersions(
      appVersion: AppVersionInfo.currentAppVersion())
    defaultOpenTMDBDetail = Self.shouldDefaultOpenTMDBDetail
    preloadTMDBDetails = Self.shouldPreloadTMDBDetails
    doubanCommentsInDetail = Self.shouldShowDoubanCommentsInDetail
    doubanRecommendationsInDetail = Self.shouldShowDoubanRecommendationsInDetail
    autoSearchNewSubscriptions = Self.shouldAutoSearchNewSubscriptions
    inAppPlaybackEnabled = PlaybackPreferences.isInAppPlaybackEnabled
    // 先记下进入设置页时的会话代际，随后 `$session` 的首次回调才不会把“当前会话”误判成变化。
    lastSessionEpoch = apiService.session.epoch
    reloadTrackSettings()
    checkKeychainStatus()
    apiService.$session
      .sink { [weak self] session in
        self?.updateStorageStatus(for: session)
      }
      .store(in: &cancellables)

    // 会话代际一变（登出、切账号、同账号自动续期），上一次手动刷新的结论就不再描述当前会话。
    // 不清掉的话「已刷新 · 5 分钟前」会挂在别的会话上，看起来像刚验证过。
    apiService.$session
      .sink { [weak self] session in
        guard let self else { return }
        self.clearRefreshOutcomeIfSessionChanged(session)
        let profile = self.apiService.profileKey(for: session)
        if self.trackProfile != profile {
          self.reloadTrackSettings(profile: profile)
        }
      }
      .store(in: &cancellables)

    // 留在设置页时切后台升级 MoviePilot 再回来，全局设置会被刷新；状态行跟着它走，不能停在旧版本。
    // 成功读到设置但版本字段为空时也要清空：这与“没有版本号时不显示”一致；读取失败沿用旧值，不下发空设置。
    apiService.$settings
      .sink { [weak self] settings in
        guard let self else { return }
        let version = normalizedBackendVersion(settings?.BACKEND_VERSION)
        guard backendVersion != version else { return }
        backendVersion = version
      }
      .store(in: &cancellables)
  }

  /// 手动刷新登录凭据（解决服务器重启或 Token 失效问题）
  func relogin() async {
    guard !isRefreshing else { return }

    isRefreshing = true
    refreshOutcome = nil
    // 冻结发起时的会话代际：刷新途中被别的登录/续期推进过，这次的结果就不再属于当前会话。
    let startedSession = apiService.sessionSnapshot()
    defer {
      isRefreshing = false
    }

    do {
      _ = try await apiService.reloginStoredSession()
      // 登录本身会换掉会话，成功路径以登录后的代际为准；
      // 同账号重登不会改变 sessionUIIdentity，SystemView 不会重建。
      let refreshedSession = apiService.sessionSnapshot()
      // 成功后主动刷新连接信息。
      await loadSystemInfo()
      // 等连接信息的这段时间里登出或被再次续期，结论已经过期。
      guard canPublishRefreshOutcome(startedFrom: refreshedSession) else { return }
      refreshOutcome = .succeeded(finishedAt: Date())
      checkKeychainStatus()
    } catch is CancellationError {
      // 刷新途中登出或被新会话取代：这次结果已经不描述任何会话，不能报成网络失败。
      refreshOutcome = nil
    } catch {
      Logger.error("[SystemViewModel] 刷新登录凭据失败: \(Self.logDescription(of: error))")
      let failure = CredentialRefreshFailure(error: error)
      // 凭据被拒 / MFA 会清空会话，ContentView 随即切到登录页，设置页和这条结论一起销毁；
      // 其余失败若期间被推进过代际，也要丢弃，避免旧请求把失败写到新会话上。
      guard canPublishRefreshOutcome(startedFrom: startedSession) else { return }
      refreshOutcome = .failed(failure)
    }
  }

  /// 会话代际一变就丢掉上一次刷新结论。
  ///
  /// 用 epoch 而不是 `uiIdentity`/用户名：同一账号重登、权限变化、自动续期都会改变会话，
  /// 旧的「已刷新」或「刷新失败」不该继续挂在新会话上；而 `uiIdentity` 恰恰会在权限变化时变，
  /// 用它判断反而会把同一次刷新的结果误丢。
  ///
  /// 不动 `isRefreshing`：在途的 `relogin()` 自己会在 defer 里收尾，
  /// 这里替它清掉会让 `guard !isRefreshing` 放开重入，出现两次并发刷新。
  private func clearRefreshOutcomeIfSessionChanged(_ session: APIServiceSessionState) {
    guard session.epoch != lastSessionEpoch else { return }
    lastSessionEpoch = session.epoch
    refreshOutcome = nil
  }

  /// 终态发布前的统一门禁：发起时的会话已经被替换（登出、切账号、自动续期）或任务被取消，
  /// 晚到的结果就不能再写到当前会话上。成功和失败共用同一个判断。
  private func canPublishRefreshOutcome(startedFrom snapshot: APIServiceSessionSnapshot) -> Bool {
    !Task.isCancelled
      && apiService.session.token != nil
      && apiService.isSessionUnchanged(from: snapshot)
  }

  /// 失败日志只留类别、错误码和 HTTP 状态。
  ///
  /// 原始错误串会带失败 URL（可能含 `user:pass@` 认证信息和查询参数）以及服务端正文，
  /// 直接落盘会把凭据写进本机日志；这里只输出排查所需的结构化摘要。
  nonisolated static func logDescription(of error: Error) -> String {
    if let apiError = error as? APIError {
      switch apiError {
      case .networkError(let underlying):
        let nsError = underlying as NSError
        return "networkError(\(nsError.domain) \(nsError.code))"
      case .gatewayStatus(let statusCode, _):
        return "gatewayStatus(\(statusCode))"
      case .serverMessage(let message):
        let status = APIService.httpStatusCode(fromServerMessage: message)
        return "serverMessage(\(status.map { "\($0)" } ?? "no-status"))"
      case .authenticationChallenge(let statusCode, _):
        return "authenticationChallenge(\(statusCode))"
      case .confirmedForbidden(let statusCode, _):
        return "confirmedForbidden(\(statusCode))"
      case .invalidURL:
        return "invalidURL"
      case .decodingError:
        return "decodingError"
      case .untrustedRedirect:
        return "untrustedRedirect"
      case .credentialsRejected:
        return "credentialsRejected"
      case .mfaUnsupported:
        return "mfaUnsupported"
      case .credentialsUnavailable:
        return "credentialsUnavailable"
      case .unauthorized:
        return "unauthorized"
      case .backendVersionUnavailable:
        return "backendVersionUnavailable"
      case .unknown:
        return "unknown"
      }
    }
    let nsError = error as NSError
    return "\(type(of: error))(\(nsError.domain) \(nsError.code))"
  }

  func logout() {
    apiService.logout()
    checkKeychainStatus()
  }

  /// 检查凭证的实际存储方式 (Keychain 或降级的 UserDefaults)
  func checkKeychainStatus() {
    updateStorageStatus(for: apiService.session)
  }

  private func updateStorageStatus(for session: APIServiceSessionState) {
    // 从单一事实来源 APIService 获取当前 App 生效的 token
    guard let activeToken = session.token, !activeToken.isEmpty else {
      // 如果没有生效的 token，则当前无任何凭证在使用
      self.storageMechanism = .none
      self.storageDescription = "未登录"
      return
    }

    // 尝试从 Keychain 中读取 token
    if apiService.isSessionStoredInKeychain == true {
      self.storageMechanism = .keychain
      self.storageDescription = "已登录（Apple 钥匙串安全存储）"
    } else {
      // 否则，虽然 App 已登录（有 activeToken），但凭证并非来自 Keychain，
      // 这说明程序已降级到使用 UserDefaults。
      self.storageMechanism = .userDefaults
      self.storageDescription = "已登录（密码明文非安全存储）"
    }
  }

  // MARK: - 系统信息加载

  /// 从后端加载系统环境和用户信息
  func loadSystemInfo() async {
    let sessionSnapshot = apiService.sessionSnapshot()
    self.serverURL = apiService.baseURL
    self.username = apiService.currentUser?.user_name ?? "未知"
    let cachedBackendVersion = normalizedBackendVersion(apiService.settings?.BACKEND_VERSION)
    self.backendVersion = cachedBackendVersion

    if apiService.isLoggedIn && apiService.canRequestSuperUserEndpoints {
      do {
        let env = try await apiService.fetchSystemEnv()
        guard apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
        if let envVersion = normalizedBackendVersion(env.VERSION) {
          self.backendVersion = envVersion
          return
        }
      } catch {
        Logger.error("[SystemViewModel] 获取后端版本号失败: \(error)")
      }
    }

    guard apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
    do {
      let settings = try await apiService.fetchSettings()
      guard apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
      // 与 `$settings` 订阅同一规则：读到设置但版本号为空时清空，不保留旧版本。
      self.backendVersion = normalizedBackendVersion(settings.BACKEND_VERSION)
    } catch {
      Logger.error("[SystemViewModel] 获取公开后端版本号失败: \(error)")
    }
  }

  private func normalizedBackendVersion(_ version: String?) -> String? {
    guard let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else {
      return nil
    }
    return trimmed
  }

  // MARK: - 站点加载

  /// 从后端加载站点列表
  func loadSites() async {
    guard apiService.canAccess(.search) else {
      availableSites = []
      siteLoadError = nil
      return
    }
    guard !isLoadingSites else { return }
    isLoadingSites = true
    siteLoadError = nil
    defer {
      isLoadingSites = false
    }
    do {
      let (sites, authoritative) = try await apiService.fetchSearchableSites()
      availableSites = sites
      loadedSitesAuthoritative = authoritative
      hasLoadedSites = true
      defaultSearchSites = defaultSearchSites
      defaultSubtitleSearchSites = defaultSubtitleSearchSites
      Logger.info("[SystemViewModel] 加载到 \(availableSites.count) 个站点\(authoritative ? "" : "（订阅域）")")
    } catch is CancellationError {
      return
    } catch {
      siteLoadError = "站点加载失败，请重试"
      Logger.error("[SystemViewModel] 加载站点失败: \(error)")
    }
  }

  // MARK: - 自定义过滤规则加载

  /// 从后端加载自定义过滤规则
  func loadCustomFilterRules() async {
    guard apiService.canRequestSuperUserEndpoints else {
      customFilterRules = []
      rulesLoadFailed = false
      return
    }
    guard !isLoadingRules else { return }
    isLoadingRules = true
    defer {
      isLoadingRules = false
    }
    do {
      let rules = try await apiService.fetchCustomFilterRules()
      customFilterRules = rules
      rulesLoadFailed = false
      Logger.info("[SystemViewModel] 加载到 \(customFilterRules.count) 个自定义过滤规则")
      // 如果选中的规则 ID 不在列表中，清除选择
      if let selectedHardId = selectedHardFilterRuleId,
        !customFilterRules.contains(where: { $0.id == selectedHardId })
      {
        Logger.warning("[SystemViewModel] 选中的硬规则 \(selectedHardId) 已不存在，清除选择")
        selectedHardFilterRuleId = nil
      }
      if let selectedSoftId = selectedSoftFilterRuleId,
        !customFilterRules.contains(where: { $0.id == selectedSoftId })
      {
        Logger.warning("[SystemViewModel] 选中的软规则 \(selectedSoftId) 已不存在，清除选择")
        selectedSoftFilterRuleId = nil
      }
    } catch is CancellationError {
      return
    } catch {
      rulesLoadFailed = true
      Logger.error("[SystemViewModel] 加载自定义过滤规则失败: \(error)")
    }
  }

  // MARK: - 静态方法：供 ViewModel 层读取当前选中规则

  /// 获取当前用户+服务器绑定的硬过滤规则 ID
  static func currentSelectedHardFilterRuleId(apiService: APIService = .shared) -> String? {
    userDefaultsKey("selectedCustomFilterRuleId", apiService: apiService)
      .flatMap { UserDefaults.standard.string(forKey: $0) }
  }

  /// 获取当前用户+服务器绑定的软过滤规则 ID
  static func currentSelectedSoftFilterRuleId(apiService: APIService = .shared) -> String? {
    userDefaultsKey("selectedSoftFilterRuleId", apiService: apiService)
      .flatMap { UserDefaults.standard.string(forKey: $0) }
  }

  /// 获取当前用户+服务器绑定的资源搜索默认站点
  static func currentDefaultSearchSites(apiService: APIService = .shared) -> Set<Int> {
    storedSiteIDs(prefix: "defaultSearchSites", apiService: apiService)
  }

  /// 获取当前用户+服务器绑定的字幕搜索默认站点
  static func currentDefaultSubtitleSearchSites(apiService: APIService = .shared) -> Set<Int> {
    storedSiteIDs(prefix: "defaultSubtitleSearchSites", apiService: apiService)
  }

  /// 获取当前用户+服务器绑定的聚合搜索默认来源；nil 表示沿用后端设置。
  static func currentDefaultMediaSearchSource(apiService: APIService = .shared) -> MediaSearchSource? {
    userDefaultsKey("defaultMediaSearchSource", apiService: apiService)
      .flatMap { UserDefaults.standard.string(forKey: $0) }
      .flatMap(MediaSearchSource.init(rawValue:))
  }

  /// 获取已按当前可用站点清理后的资源搜索默认站点字符串。
  static func normalizedDefaultSearchSitesString(
    apiService: APIService = .shared
  ) async -> String? {
    await resolvedDefaultSearchSitesString(prefix: "defaultSearchSites", apiService: apiService)
  }

  /// 获取已按当前可用站点清理后的字幕搜索默认站点字符串。
  static func normalizedDefaultSubtitleSearchSitesString(
    apiService: APIService = .shared
  ) async -> String? {
    await resolvedDefaultSearchSitesString(prefix: "defaultSubtitleSearchSites", apiService: apiService)
  }

  private static func resolvedDefaultSearchSitesString(prefix: String, apiService: APIService) async -> String? {
    guard apiService.canAccess(.search) else { return nil }
    let snapshot = apiService.sessionSnapshot()
    let selection = storedSiteIDs(prefix: prefix, apiService: apiService)
    do {
      let (sites, authoritative) = try await apiService.fetchSearchableSites()
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
      let scope = SearchSiteScope(sites: sites, authoritative: authoritative)
      return scope.query(for: scope.normalized(selection))
    } catch is CancellationError {
      return nil
    } catch {
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
      Logger.error("[SystemViewModel] 加载默认搜索站点失败: \(error)")
      return SearchSiteScope(sites: [], authoritative: false).query(for: selection)
    }
  }

  /// 豆瓣/Bangumi/AniList 条目是否默认先识别 TMDB 并打开 TMDB 详情页。
  static var shouldDefaultOpenTMDBDetail: Bool {
    guard UserDefaults.standard.object(forKey: defaultOpenTMDBDetailKey) != nil else {
      return true
    }
    return UserDefaults.standard.bool(forKey: defaultOpenTMDBDetailKey)
  }

  static var shouldPreloadTMDBDetails: Bool {
    guard UserDefaults.standard.object(forKey: preloadTMDBDetailsKey) != nil else {
      return true
    }
    return UserDefaults.standard.bool(forKey: preloadTMDBDetailsKey)
  }

  /// 详情页是否显示豆瓣短评/影评。默认开启。
  static var shouldShowDoubanCommentsInDetail: Bool {
    guard UserDefaults.standard.object(forKey: doubanCommentsInDetailKey) != nil else {
      return true
    }
    return UserDefaults.standard.bool(forKey: doubanCommentsInDetailKey)
  }

  /// 详情页是否显示豆瓣推荐。默认开启。
  static var shouldShowDoubanRecommendationsInDetail: Bool {
    guard UserDefaults.standard.object(forKey: doubanRecommendationsInDetailKey) != nil else {
      return true
    }
    return UserDefaults.standard.bool(forKey: doubanRecommendationsInDetailKey)
  }

  static var shouldAutoSearchNewSubscriptions: Bool {
    guard UserDefaults.standard.object(forKey: autoSearchNewSubscriptionsKey) != nil else {
      return true
    }
    return UserDefaults.standard.bool(forKey: autoSearchNewSubscriptionsKey)
  }

  private func storedSiteIDs(prefix: String) -> Set<Int> {
    Self.storedSiteIDs(prefix: prefix, apiService: apiService)
  }

  private func updateStoredSiteIDs(_ sites: Set<Int>, prefix: String) {
    guard let key = Self.userDefaultsKey(prefix, apiService: apiService) else { return }
    let array = normalizeDefaultSearchSites(sites).sorted()
    if array.isEmpty {
      UserDefaults.standard.removeObject(forKey: key)
    } else {
      UserDefaults.standard.set(array, forKey: key)
    }
    objectWillChange.send()
  }

  private func normalizeDefaultSearchSites(_ sites: Set<Int>) -> Set<Int> {
    SearchSiteScope(sites: availableSites, authoritative: hasLoadedSites && loadedSitesAuthoritative)
      .normalized(sites)
  }

  private static func storedSiteIDs(prefix: String, apiService: APIService) -> Set<Int> {
    guard let key = userDefaultsKey(prefix, apiService: apiService) else { return [] }
    let array = UserDefaults.standard.array(forKey: key) as? [Int] ?? []
    return Set(array)
  }
}

extension Notification.Name {
  /// 详情页的豆瓣开关变了：已经打开的详情页据此刷新显示。
  nonisolated static let detailDoubanPreferencesDidChange = Notification.Name(
    "detailDoubanPreferencesDidChange")
}
