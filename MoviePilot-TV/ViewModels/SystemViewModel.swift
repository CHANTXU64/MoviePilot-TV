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

@MainActor
class SystemViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  // 设置页可能仍在退场。只有所属客户端有效时，才允许读写管理器上的登录状态。
  private var activeManager: SessionManager? {
    apiService.isValid ? apiService.sessionManager : nil
  }

  var storageLocation: StoredSessionMarker.Storage? {
    apiService.isLoggedIn ? activeManager?.storageLocation : nil
  }

  var storageDescription: String {
    switch storageLocation {
    case nil: return "未登录"
    case .keychain: return "钥匙串保存"
    case .userDefaults: return "明文保存"
    case .tombstone: return "仅本次登录有效"
    }
  }

  var plaintextPermission: PlaintextPermission {
    activeManager?.plaintextPermission ?? .none
  }

  func revokePlaintextConsent(for snapshot: APIServiceSessionSnapshot) {
    activeManager?.revokePlaintextConsent(for: snapshot)
  }

  // MARK: - 系统信息
  @Published var serverURL: String = ""
  @Published var username: String = ""
  @Published private var versionInfo: (value: String?, environmentCredential: UUID?) = (nil, nil)
  /// 管理员读取的环境版本只用于展示，不代替基础设置对写入协议的确认。
  var backendVersion: String? {
    get { versionInfo.value }
    set { versionInfo = (newValue, nil) }
  }

  var backendVersionText: String {
    guard let backendVersion else { return "未知" }
    if case .provisional = apiService.backendVersion,
      versionInfo.environmentCredential != apiService.session.credentialID {
      return backendVersion + "（上次确认）"
    }
    return backendVersion
  }
  private let apiService: APIService
  private let appUpdateService: AppUpdateService
  private let manifestService: CompatibilityManifestService
  private var cancellables = Set<AnyCancellable>()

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
  private let siteFilter: SiteFilterViewModel
  var availableSites: [Site] { siteFilter.availableSites }
  var isLoadingSites: Bool { siteFilter.isLoadingSites }
  var siteLoadError: String? { siteFilter.siteLoadError }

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
  @Published private(set) var rulesLoadError: String?
  var rulesLoadFailed: Bool { rulesLoadError != nil }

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
    apiService: APIService
  ) -> String? {
    let service = apiService
    guard let profileKey = service.profileKey else { return nil }
    let key = "\(prefix)_\(profileKey)"
    let defaults = UserDefaults.standard
    if service.session.canMaintainAccount, defaults.object(forKey: key) == nil,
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
    apiService: APIService,
    appUpdateService: AppUpdateService = .shared,
    manifestService: CompatibilityManifestService = .shared
  ) {
    self.apiService = apiService
    self.siteFilter = SiteFilterViewModel(apiService: apiService)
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
    reloadTrackSettings()
    siteFilter.objectWillChange
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)
    // 同意或撤回只改变本机的保存状态，不会切换会话。
    activeManager?.objectWillChange
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)

    // 页面因换号退场时不能加载新账号的音轨和字幕偏好。
    activeManager?.sessions
      .sink { [weak self] _ in
        guard let self else { return }
        let profile = self.apiService.isValid ? self.apiService.profileKey : nil
        if self.trackProfile != profile {
          self.reloadTrackSettings(profile: profile)
        }
      }
      .store(in: &cancellables)

    // 留在设置页时切后台升级 MoviePilot 再回来，全局设置会被刷新；状态行跟着它走，不能停在旧版本。
    // 成功读到设置但版本字段为空时也要清空：这与“没有版本号时不显示”一致；读取失败沿用旧值，不下发空设置。
    apiService.ruleAccessChanges.filter { $0 != .available }.sink { [weak self] _ in
      self?.customFilterRules = []
      self?.rulesLoadError = nil
    }.store(in: &cancellables)
    apiService.$settings
      .sink { [weak self] settings in
        guard let self else { return }
        let version = normalizedBackendVersion(settings?.BACKEND_VERSION)
        guard backendVersion != version || versionInfo.environmentCredential != nil else { return }
        backendVersion = version
      }
      .store(in: &cancellables)
  }

  func logout() {
    activeManager?.logout()
  }

  // MARK: - 系统信息加载

  /// 从后端加载系统环境和用户信息
  func loadSystemInfo() async {
    let sessionSnapshot = apiService.sessionSnapshot()
    let credential = apiService.session.credentialID
    self.serverURL = apiService.baseURL
    self.username = apiService.currentUser?.user_name ?? "未知"
    let cachedBackendVersion = normalizedBackendVersion(apiService.settings?.BACKEND_VERSION)
    self.backendVersion = cachedBackendVersion

    if apiService.isLoggedIn && apiService.canRequestSuperUserEndpoints {
      do {
        let env = try await apiService.fetchSystemEnv()
        guard apiService.isSessionUnchanged(from: sessionSnapshot),
          apiService.session.credentialID == credential else { return }
        if let envVersion = normalizedBackendVersion(env.VERSION) {
          versionInfo = (envVersion, credential)
          return
        }
      } catch {
        Logger.error("[SystemViewModel] 获取后端版本号失败: \(error)")
      }
    }

    guard apiService.isSessionUnchanged(from: sessionSnapshot),
      apiService.session.credentialID == credential else { return }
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
    await siteFilter.loadSites { [self] scope in
      // 只用刚刚返回的完整配置清理偏好，刷新失败时保留的列表只供展示和搜索。
      guard scope.range == .all else { return }
      let resource = scope.normalized(defaultSearchSites)
      let subtitle = scope.normalized(defaultSubtitleSearchSites)
      if resource != defaultSearchSites { defaultSearchSites = resource }
      if subtitle != defaultSubtitleSearchSites { defaultSubtitleSearchSites = subtitle }
    }
  }

  // MARK: - 自定义过滤规则加载

  /// 从后端加载自定义过滤规则
  func loadCustomFilterRules() async {
    guard apiService.accessPolicy.canReadRules else {
      customFilterRules = []
      rulesLoadError = nil
      return
    }
    guard !isLoadingRules else { return }
    isLoadingRules = true
    defer {
      isLoadingRules = false
    }
    do {
      let rules = try await apiService.fetchCustomFilterRules()
      guard apiService.isValid, apiService.accessPolicy.canReadRules, !Task.isCancelled else { return }
      customFilterRules = rules
      rulesLoadError = nil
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
      guard apiService.isValid, apiService.accessPolicy.canReadRules, !Task.isCancelled else { return }
      rulesLoadError = APIError.readFailureText(error, fallback: "暂时无法加载过滤规则。")
      Logger.error("[SystemViewModel] 加载自定义过滤规则失败: \(error)")
    }
  }

  // MARK: - 静态方法：供 ViewModel 层读取当前选中规则

  /// 获取当前用户+服务器绑定的硬过滤规则 ID
  static func currentSelectedHardFilterRuleId(apiService: APIService) -> String? {
    userDefaultsKey("selectedCustomFilterRuleId", apiService: apiService)
      .flatMap { UserDefaults.standard.string(forKey: $0) }
  }

  /// 获取当前用户+服务器绑定的软过滤规则 ID
  static func currentSelectedSoftFilterRuleId(apiService: APIService) -> String? {
    userDefaultsKey("selectedSoftFilterRuleId", apiService: apiService)
      .flatMap { UserDefaults.standard.string(forKey: $0) }
  }

  /// 获取当前用户+服务器绑定的资源搜索默认站点
  static func currentDefaultSearchSites(apiService: APIService) -> Set<Int> {
    storedSiteIDs(prefix: "defaultSearchSites", apiService: apiService)
  }

  /// 获取当前用户+服务器绑定的字幕搜索默认站点
  static func currentDefaultSubtitleSearchSites(apiService: APIService) -> Set<Int> {
    storedSiteIDs(prefix: "defaultSubtitleSearchSites", apiService: apiService)
  }

  /// 获取当前用户+服务器绑定的聚合搜索默认来源；nil 表示沿用后端设置。
  static func currentDefaultMediaSearchSource(apiService: APIService) -> MediaSearchSource? {
    userDefaultsKey("defaultMediaSearchSource", apiService: apiService)
      .flatMap { UserDefaults.standard.string(forKey: $0) }
      .flatMap(MediaSearchSource.init(rawValue:))
  }

  /// 获取已按当前可用站点清理后的资源搜索默认站点字符串。
  static func normalizedDefaultSearchSitesString(
    apiService: APIService
  ) async -> String? {
    await resolvedDefaultSearchSitesString(prefix: "defaultSearchSites", apiService: apiService)
  }

  /// 获取已按当前可用站点清理后的字幕搜索默认站点字符串。
  static func normalizedDefaultSubtitleSearchSitesString(
    apiService: APIService
  ) async -> String? {
    await resolvedDefaultSearchSitesString(prefix: "defaultSubtitleSearchSites", apiService: apiService)
  }

  private static func resolvedDefaultSearchSitesString(prefix: String, apiService: APIService) async -> String? {
    guard apiService.accessPolicy.canSearchResources else { return nil }
    let snapshot = apiService.sessionSnapshot()
    let selection = storedSiteIDs(prefix: prefix, apiService: apiService)
    do {
      let scope = try await apiService.fetchSearchableSites()
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
      return scope.query(for: scope.normalized(selection))
    } catch is CancellationError {
      return nil
    } catch {
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
      Logger.error("[SystemViewModel] 加载默认搜索站点失败: \(error)")
      return SearchSiteScope.unavailable.query(for: selection)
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
    let array = sites.sorted()
    if array.isEmpty {
      UserDefaults.standard.removeObject(forKey: key)
    } else {
      UserDefaults.standard.set(array, forKey: key)
    }
    objectWillChange.send()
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
