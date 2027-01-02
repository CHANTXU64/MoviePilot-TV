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

  @discardableResult
  func revokePlaintextConsent(for snapshot: APIServiceSessionSnapshot) -> Bool {
    activeManager?.revokePlaintextConsent(for: snapshot) ?? true
  }

  // MARK: - 系统信息
  @Published var serverURL: String = ""
  @Published var username: String = ""
  @Published private var versionInfo: (value: String?, edition: MoviePilotEdition, environmentCredential: UUID?) =
    (nil, .standard, nil)
  /// 管理员读取的环境版本只用于展示，不代替基础设置对写入协议的确认。
  var backendVersion: String? {
    get { versionInfo.value }
    set { versionInfo = (newValue, apiService.backendEdition, nil) }
  }

  private var isHistoricalBackendVersion: Bool {
    if let credential = versionInfo.environmentCredential {
      return credential != apiService.session.credentialID || apiService.session.ownership.credentialRejected == true
    }
    if case .provisional = apiService.backendVersion { return true }
    return false
  }

  var backendVersionText: String {
    guard let backendVersion else { return "未知" }
    let text = versionInfo.edition.versionText(backendVersion)
    return isHistoricalBackendVersion ? text + "（上次确认）" : text
  }
  private let apiService: APIService

  private let versionChecks: AppVersionChecks
  private var cancellables = Set<AnyCancellable>()

  var appVersion: String { versionChecks.appVersion }

  var latestCompatibleMoviePilotVersion: String {
    guard let version = displayCompatibilityRegistry.versions.last(where: { !compatibility.isIncompatible($0) })
    else { return "暂无" }
    return versionInfo.edition.versionText(version.description)
  }

  // MARK: - 设置页版本状态

  private var compatibility: CompatibilityManifest.Snapshot { versionChecks.compatibility }

  /// 展示用登记表：在内置登记表上追加远端已验证的新版本。
  /// 功能可用性、已知缺陷门禁和“版本过低”弹窗仍只看 `BackendCompatibilityRegistry.current`。
  private var displayCompatibilityRegistry: BackendCompatibilityRegistry {
    if versionInfo.edition == .lite { return .lite }
    return CompatibilityManifest.displayRegistry(adding: compatibility.versions)
  }

  struct StatusLine: Hashable {
    let text: String
    var isIncompatible = false
  }

  private var confirmedDisplayVersion: MoviePilotVersion? {
    if versionInfo.environmentCredential != nil {
      return isHistoricalBackendVersion ? nil : MoviePilotVersion(backendVersion)
    }
    return apiService.backendVersion.confirmed
  }

  /// 设置页 Logo 下方的后端状态行；nil 表示不显示。
  var backendVersionStatusLine: StatusLine? {
    guard !isHistoricalBackendVersion else { return nil }
    if let version = MoviePilotVersion(backendVersion), version >= BackendCompatibilityRegistry.current.minimumVersion,
      compatibility.isIncompatible(version)
    {
      guard confirmedDisplayVersion == version else { return nil }
      return StatusLine(text: "当前连接的 \(versionInfo.edition.name) \(version) 与此版本的 MoviePilot-TV 不兼容", isIncompatible: true)
    }
    return BackendVersionStatusText.line(for: backendVersion, registry: displayCompatibilityRegistry, edition: versionInfo.edition)
      .map { StatusLine(text: $0) }
  }

  var availableAppUpdateVersion: String? { versionChecks.availableUpdate(for: confirmedDisplayVersion) }

  /// 设置页 Logo 下方最多两行：后端一行，App 更新一行；都没事时不显示。
  var versionStatusLines: [StatusLine] {
    [
      backendVersionStatusLine,
      availableAppUpdateVersion.map { StatusLine(text: "有新版本 \($0)，请在原安装渠道查看更新") },
    ].compactMap { $0 }
  }

  func checkVersionsIfNeeded() async {
    await versionChecks.refreshIfNeeded()
  }

  // MARK: - 详情页设置

  private static let preloadTMDBDetailsKey = "preloadTMDBDetails"
  static let defaultOpenTMDBDetailKey = "defaultOpenTMDBDetail"

  var focusEmphasisEnabled: Bool {
    get { apiService.accountData.focusEmphasisEnabled }
    set { apiService.accountData.setBool(newValue, for: .focusEmphasis) }
  }

  // MARK: - 这台 Apple TV 上共用的媒体服务器选择

  struct MediaServerOption: Identifiable, Equatable {
    let name: String
    let type: String
    var access: PlaybackServer.Access?
    var id: String { name }

    var displayName: String {
      let label: String = switch MediaServerType(rawValue: type.lowercased()) {
      case .emby: "Emby"
      case .jellyfin: "Jellyfin"
      case .plex: "Plex"
      case .trimemedia: "飞牛"
      case .ugreen: "绿联"
      case .zspace: "极空间"
      case .vyo: "Vyo"
      case .local: "本地媒体库"
      default: type
      }
      return name.caseInsensitiveCompare(label) == .orderedSame ? name : "\(name) · \(label)"
    }
  }

  @Published private(set) var mediaServerOptions: [MediaServerOption] = []
  @Published private(set) var mediaServerState: SourceCatalogState = .idle
  @Published private(set) var waitingForPlaybackFinish = false

  var mediaServerSelection: MediaServerSelection { apiService.accountData.mediaServerSelection }

  var mediaServerSummary: String {
    switch mediaServerSelection {
    case .excluding(let names): names.isEmpty ? "全部" : "已排除 \(names.count) 台"
    case .only(let names): names.isEmpty ? "全部关闭" : "已选 \(names.count) 台"
    }
  }

  /// 只读名单，不经过连接池，打开选项时不会逐台探测连接或统计媒体库。
  func loadMediaServerOptions(forceRefresh: Bool = true) async {
    let session = apiService.sessionSnapshot()
    mediaServerState = .loading
    do {
      let playback = apiService.sessionScope.playbackCoordinator
      if playback.isFinishingPlayback {
        waitingForPlaybackFinish = true
        defer { waitingForPlaybackFinish = false }
        await playback.waitForPlaybackFinish()
        try apiService.validateSessionSnapshot(session)
      }
      let servers = try await apiService.playbackServers(forceRefresh: forceRefresh, requireComplete: true)
      try apiService.validateSessionSnapshot(session)
      var seen = Set<String>()
      mediaServerOptions = servers.compactMap { server in
        guard server.isEnabled, server.type.nilIfBlank != nil, seen.insert(server.name).inserted else { return nil }
        return MediaServerOption(name: server.name, type: server.type,
          access: PlaybackServerPool.configuredAccess(for: server, version: apiService.backendVersion))
      }
      mediaServerState = .loaded
    } catch {
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
      mediaServerState = .failed(APIError.readFailureReason(error) ?? "未能读取媒体服务器列表")
    }
  }

  func selectMediaServers(_ selected: MediaServerSelection) -> Bool {
    guard selected != mediaServerSelection else { return true }
    guard selected == .all || !apiService.sessionScope.playbackCoordinator.isFinishingPlayback else { return false }
    return apiService.accountData.setMediaServerSelection(selected)
  }

  func setMediaServer(_ name: String, enabled: Bool) -> Bool {
    guard mediaServerState == .loaded else { return false }
    return selectMediaServers(mediaServerSelection.setting(name, enabled: enabled))
  }

  var showContinueWatching: Bool {
    get { apiService.accountData.bool(for: .showContinueWatching) }
    set { apiService.accountData.setBool(newValue, for: .showContinueWatching) }
  }

  var showLatestMedia: Bool {
    get { apiService.accountData.bool(for: .showLatestMedia) }
    set { apiService.accountData.setBool(newValue, for: .showLatestMedia) }
  }

  var autoRecognizeLibraryItems: Bool {
    get { apiService.accountData.bool(for: .autoRecognizeLibraryItems) }
    set { apiService.accountData.setBool(newValue, for: .autoRecognizeLibraryItems) }
  }

  /// 打开豆瓣/Bangumi/AniList 条目时是否先识别 TMDB 并打开 TMDB 详情页；识别不到或超过等待时间再打开原来源详情页。
  /// 只在后端共享映射与按需识别/上报 API 可用（v3.2.9 起且版本可解析）时显示和生效。默认开启。
  var defaultOpenTMDBDetail: Bool {
    get { Self.shouldDefaultOpenTMDBDetail }
    set {
      objectWillChange.send()
      UserDefaults.standard.set(newValue, forKey: Self.defaultOpenTMDBDetailKey)
    }
  }

  /// 是否在豆瓣/Bangumi 详情识别完成后预加载对应 TMDB 详情。默认开启。
  var preloadTMDBDetails: Bool {
    get { Self.shouldPreloadTMDBDetails }
    set {
      objectWillChange.send()
      UserDefaults.standard.set(newValue, forKey: Self.preloadTMDBDetailsKey)
    }
  }

  var showsLiveTVPage: Bool {
    get { apiService.accountData.bool(for: .showsLiveTVPage) }
    set { apiService.accountData.setBool(newValue, for: .showsLiveTVPage) }
  }

  var simplifySingleSeason: Bool {
    get { apiService.accountData.bool(for: .simplifySingleSeason) }
    set { apiService.accountData.setBool(newValue, for: .simplifySingleSeason) }
  }

  /// 详情页是否显示豆瓣短评/影评。默认开启。
  var doubanCommentsInDetail: Bool {
    get { apiService.accountData.bool(for: .doubanComments) }
    set { apiService.accountData.setBool(newValue, for: .doubanComments) }
  }

  /// 详情页是否显示豆瓣推荐（放在「TMDB推荐」行上面）。默认开启。
  var doubanRecommendationsInDetail: Bool {
    get { apiService.accountData.bool(for: .doubanRecommendations) }
    set { apiService.accountData.setBool(newValue, for: .doubanRecommendations) }
  }

  /// 新增订阅保存后是否立即触发一次手动搜索。默认开启，保持现有 TV 行为。
  var autoSearchNewSubscriptions: Bool {
    get { apiService.accountData.bool(for: .autoSearchNewSubscriptions) }
    set { apiService.accountData.setBool(newValue, for: .autoSearchNewSubscriptions) }
  }

  /// 应用内播放开关，默认开；当前账号的后端版本不满足要求时设置页不让打开，入口也不显示（见 `InAppPlaybackAvailability`）。
  @Published var inAppPlaybackEnabled: Bool = true {
    didSet { PlaybackPreferences.setInAppPlaybackEnabled(inAppPlaybackEnabled) }
  }

  /// 要转码的蓝光音轨（TrueHD、DTS-HD 等）用无损多声道输出，默认关（见 `PlaybackPreferences.losslessSurroundAudio`）。
  @Published var losslessSurroundAudio: Bool = PlaybackPreferences.losslessSurroundAudio {
    didSet { PlaybackPreferences.setLosslessSurroundAudio(losslessSurroundAudio) }
  }

  /// 跳过 Emby 专用连接，统一由 MoviePilot 提供播放信息。
  @Published var moviePilotOnly: Bool = PlaybackPreferences.moviePilotOnly {
    didSet {
      guard moviePilotOnly != oldValue else { return }
      PlaybackPreferences.setMoviePilotOnly(moviePilotOnly)
    }
  }

  @Published var playbackTuning = PlaybackTuning.read() {
    didSet { if playbackTuning != oldValue { playbackTuning.save() } }
  }

  @Published private(set) var trackSettings = TrackSettings()
  private var trackPartitionID: String?

  var trackSettingUnavailableHint: String? {
    apiService.accountData.hasPreferenceAccount ? nil : "账号信息恢复后才能修改"
  }

  func setTrackSetting<Value>(_ path: WritableKeyPath<TrackSettings, Value>, to value: Value) {
    guard let trackPartitionID, trackPartitionID == apiService.accountData.preferencePartitionID else { return }
    let store = TrackMemoryStore(accountData: apiService.accountData)
    var updated = store.settings
    updated[keyPath: path] = value
    guard store.saveSettings(updated) else { return }
    trackSettings = updated
  }

  func selectDefaultTextStyle(_ style: SubtitleTextStyle) {
    setTrackSetting(\.defaultTextStyle, to: style)
  }

  func skipMode(_ kind: PlaybackSkipKind) -> PlaybackSkipMode {
    kind.mode(in: apiService.accountData)
  }

  func setSkipMode(_ mode: PlaybackSkipMode, for kind: PlaybackSkipKind) -> Bool {
    let account = apiService.accountData
    guard let trackPartitionID, trackPartitionID == account.preferencePartitionID,
      account.setString(mode.rawValue, for: kind.preference, policy: .userIntent) else { return false }
    return account.string(for: kind.preference) == mode.rawValue
  }

  @Published private(set) var playbackMemoryStatusLine: String?

  private func reloadPlaybackMemoryStatus() {
    let dates = apiService.accountData.playbackMemoryLossDates()
    guard let latest = dates.values.max() else {
      playbackMemoryStatusLine = nil
      return
    }
    let kinds = dates.filter { Calendar.current.isDate($0.value, inSameDayAs: latest) }
    let labels: [([AccountPreferenceID], String)] = [
      ([.trackMemory], "音轨字幕"), ([.playbackVersionMemory], "版本"), ([.seriesSkipMemory], "片头片尾"),
      ([.episodeFileMemory, .movieFileMemory], "文件"),
    ]
    let names = labels.compactMap { ids, name in ids.contains { kinds[$0] != nil } ? name : nil }
    let name = names.joined(separator: names.count == 2 ? "和" : "、")
    let date = latest.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN")))
    playbackMemoryStatusLine = "\(date)：部分影片的\(name)选择已丢失，需要重新选"
  }

  func clearPlaybackMemory(for snapshot: APIServiceSessionSnapshot) {
    let account = apiService.accountData
    guard apiService.isSessionUnchanged(from: snapshot),
      let trackPartitionID, trackPartitionID == account.preferencePartitionID
    else { return }
    var failed: [String] = []
    if !TrackMemoryStore(accountData: account).clear() { failed.append("选轨") }
    if !PlaybackVersionStore(accountData: account).clear() { failed.append("选版") }
    if !apiService.sessionScope.playbackCoordinator.discSearch.clearChoices(apiService) { failed.append("选盘") }
    if !SeriesSkipStore(accountData: account).clear() { failed.append("片头片尾") }
    let episodeFiles = EpisodeFileMemory(data: account).clear()
    if !episodeFiles.clearedSeries.isEmpty {
      apiService.sessionScope.playbackCoordinator.episodeFilePreferencesCleared(for: episodeFiles.clearedSeries)
    }
    if !MovieFileMemory(data: account).clear() || !episodeFiles.succeeded { failed.append("首选文件") }
    guard failed.isEmpty else {
      playbackMemoryStatusLine = "清除\(failed.joined(separator: "、"))记忆未完成，请重试"
      return
    }
    reloadPlaybackMemoryStatus()
  }

  private func reloadTrackSettings() {
    trackPartitionID = apiService.accountData.preferencePartitionID
    trackSettings = TrackMemoryStore(accountData: apiService.accountData).settings
  }

  /// 当前账号和后端版本是否支持应用内播放。
  var backendSupportsInAppPlayback: Bool {
    apiService.playbackAvailability.isSupported
  }

  var inAppPlaybackDescription: String {
    let description = "直接在 App 里播放媒体库的影片。"
    guard apiService.backendVersion.confirmedSupports(EmbyAccountBinding.minimumVersion) else { return description }
    return description + "想和家人分开记录观看进度，请在 MoviePilot 网页的“个人信息”里绑定媒体服务器账号。"
  }

  /// 「播放」设置页的行。
  enum PlaybackSettingRow: Hashable {
    /// 后端版本不够：说明版本要求，按下重新读取后端版本（升级后不用重启 App）。
    case versionRequirement
    case inAppPlayback
    /// 播放选项里要不要显示「查找蓝光原盘」。和目录映射一样，当前账号能用蓝光查找时才列出。
    case discSearchButton
    /// 媒体服务器和 MoviePilot 的目录对应关系。普通用户也列出，写明要管理员修改。
    case discMappings
    case upscaling, upscaleMode, preferAtmos, dolbyVision
    case readAhead, fastStart, nativeVideoFrameRecovery
    /// 无损环绕声。同样只作用于应用内播放器。
    case losslessSurroundAudio
    case skip(PlaybackSkipKind)
    case audioLanguage, subtitleLanguage, subtitleMode, defaultTextStyle
    case clearMemory
    /// 强制经 MoviePilot 中转。只在后端支持经 MoviePilot 播放时列出，所有账号都能看到。
    case moviePilotOnly
    #if MPTV_YOUTUBE_IN_APP
    case forceYouTubeApp
    #endif
    #if DEBUG || TESTING
    case discScanDiagnostics, nativeVideoFrameDiagnostics
    #endif
  }

  /// 「播放」设置页的分组。
  struct PlaybackSettingSection: Equatable, Identifiable {
    let title: String?
    let rows: [PlaybackSettingRow]
    /// 打开应用内播放时第一组会多出一行，分组不能跟着换，不然焦点会从开关上掉下来。
    var id: PlaybackSettingRow? { rows.first }
  }

  var playbackSettingSections: [PlaybackSettingSection] {
    Self.playbackSettingSections(
      availability: apiService.playbackAvailability, inAppPlaybackEnabled: inAppPlaybackEnabled,
      offersDiscSearch: apiService.canOfferDiscSearch,
      upscaling: UpscaleAvailability.resolved(preference: playbackTuning.upscaling))
  }

  var playbackSettingRows: [PlaybackSettingRow] {
    playbackSettingSections.flatMap(\.rows)
  }

  /// 当前账号的后端版本不满足要求时只有版本说明，开关打不开；开关关着时，「超分辨率」「无损环绕声」都不显示
  /// ——它们都只作用于应用内播放器，功能没启用时摆出来没有意义。
  static func playbackSettingSections(
    availability: InAppPlaybackAvailability, inAppPlaybackEnabled: Bool, offersDiscSearch: Bool, upscaling: Bool = false
  ) -> [PlaybackSettingSection] {
    guard availability.isSupported else { return [.init(title: nil, rows: [.versionRequirement])] }
    guard inAppPlaybackEnabled else { return [.init(title: nil, rows: [.inAppPlayback])] }
    return [
      .init(title: nil, rows: offersDiscSearch ? [.inAppPlayback, .discSearchButton] : [.inAppPlayback]),
      .init(title: "画面", rows: upscaling
        ? [.upscaling, .upscaleMode, .preferAtmos, .dolbyVision] : [.upscaling, .dolbyVision]),
      .init(title: "声音", rows: [.losslessSurroundAudio]),
      .init(title: "网络", rows: [.readAhead]),
      .init(title: "播放记忆", rows: [.clearMemory]),
    ] + (offersDiscSearch ? [.init(title: nil, rows: [.discMappings])] : [])
  }

  var playbackPreferenceSections: [PlaybackSettingSection] {
    Self.playbackPreferenceSections(
      availability: apiService.playbackAvailability, inAppPlaybackEnabled: inAppPlaybackEnabled)
  }

  /// 「播放偏好」设置页的分组。都只作用于应用内播放器，用不了应用内播放时为空，入口也不显示。
  static func playbackPreferenceSections(
    availability: InAppPlaybackAvailability, inAppPlaybackEnabled: Bool
  ) -> [PlaybackSettingSection] {
    guard availability.isSupported, inAppPlaybackEnabled else { return [] }
    return [
      .init(title: "语言与字幕", rows: [.audioLanguage, .subtitleLanguage, .subtitleMode, .defaultTextStyle]),
      .init(title: "片头片尾", rows: [.skip(.intro), .skip(.credits)]),
    ]
  }

  var advancedSettingRows: [PlaybackSettingRow] {
    Self.advancedSettingRows(
      availability: apiService.playbackAvailability, inAppPlaybackEnabled: inAppPlaybackEnabled)
  }

  /// 「关于 > 高级」里和播放有关的行，用来排查播放问题。都只作用于应用内播放器，用不了应用内播放时为空。
  static func advancedSettingRows(
    availability: InAppPlaybackAvailability, inAppPlaybackEnabled: Bool
  ) -> [PlaybackSettingRow] {
    guard availability.isSupported, inAppPlaybackEnabled else { return [] }
    var rows: [PlaybackSettingRow] = [.fastStart, .nativeVideoFrameRecovery]
    if availability.backendVersion.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion) {
      rows.append(.moviePilotOnly)
    }
    #if MPTV_YOUTUBE_IN_APP
    rows.append(.forceYouTubeApp)
    #endif
    #if DEBUG || TESTING
    rows += [.discScanDiagnostics, .nativeVideoFrameDiagnostics]
    #endif
    return rows
  }

  static func playbackSettingRows(
    availability: InAppPlaybackAvailability, inAppPlaybackEnabled: Bool, offersDiscSearch: Bool
  ) -> [PlaybackSettingRow] {
    playbackSettingSections(
      availability: availability, inAppPlaybackEnabled: inAppPlaybackEnabled, offersDiscSearch: offersDiscSearch
    ).flatMap(\.rows)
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
    let tuning = PlaybackTuning.read()
    if playbackTuning != tuning { playbackTuning = tuning }
    reloadTrackSettings()
    reloadPlaybackMemoryStatus()
    let enabled = PlaybackPreferences.isInAppPlaybackEnabled
    if inAppPlaybackEnabled != enabled { inAppPlaybackEnabled = enabled }
    let lossless = PlaybackPreferences.losslessSurroundAudio
    if losslessSurroundAudio != lossless { losslessSurroundAudio = lossless }
    let moviePilotOnly = PlaybackPreferences.moviePilotOnly
    if self.moviePilotOnly != moviePilotOnly { self.moviePilotOnly = moviePilotOnly }
  }

  // MARK: - 站点设置
  private let siteFilter: SiteFilterViewModel
  var availableSites: [Site] { siteFilter.availableSites }
  var siteChoiceScope: SearchSiteScope {
    isLoadingSites || siteLoadError != nil ? .unavailable : siteFilter.siteScope
  }
  func siteChoiceLabel(_ ids: Set<Int>) -> String { siteFilter.siteScope.selectionLabel(ids) }
  func needsSiteSelection(_ ids: Set<Int>) -> Bool { siteFilter.siteScope.resolve(ids) == .needsSelection }
  var isLoadingSites: Bool { siteFilter.isLoadingSites }
  var siteLoadError: String? { siteFilter.siteLoadError }

  /// 资源搜索默认站点（按当前账号分区）
  var defaultSearchSites: Set<Int> {
    get { apiService.accountData.intSet(for: .defaultSearchSites) }
    set {
      apiService.accountData.setIntSet(
        siteChoiceScope.normalized(newValue, replacing: self.defaultSearchSites),
        for: .defaultSearchSites, policy: .userIntent)
    }
  }

  /// 字幕搜索默认站点。和资源搜索分开保存，避免资源站点把字幕搜索带空。
  var defaultSubtitleSearchSites: Set<Int> {
    get { apiService.accountData.intSet(for: .defaultSubtitleSearchSites) }
    set {
      apiService.accountData.setIntSet(
        siteChoiceScope.normalized(newValue, replacing: self.defaultSubtitleSearchSites),
        for: .defaultSubtitleSearchSites, policy: .userIntent)
    }
  }

  /// 聚合搜索默认来源（按当前账号分区）；nil 表示沿用后端设置。
  var defaultMediaSearchSource: MediaSearchSource? {
    get {
      apiService.accountData.string(for: .defaultMediaSearchSource)
        .flatMap(MediaSearchSource.init(rawValue:))
    }
    set {
      if apiService.accountData.setString(
        newValue?.rawValue, for: .defaultMediaSearchSource, policy: .userIntent)
      {
        SearchDefaultsChange.post(apiService: apiService)
      }
    }
  }

  // MARK: - 自定义过滤规则
  @Published var customFilterRules: [CustomRule] = []
  @Published var isLoadingRules: Bool = false
  /// 规则加载失败标记（成功空视为有效结果；失败保留旧数组并置位）
  @Published private(set) var rulesLoadError: String?
  var rulesLoadFailed: Bool { rulesLoadError != nil }

  /// 当前选中的硬过滤规则 ID（按当前账号分区）
  var selectedHardFilterRuleId: String? {
    get { apiService.accountData.string(for: .hardFilterRuleID) }
    set { apiService.accountData.setString(newValue, for: .hardFilterRuleID, policy: .userIntent) }
  }

  /// 当前选中的软过滤规则 ID（按当前账号分区）
  var selectedSoftFilterRuleId: String? {
    get { apiService.accountData.string(for: .softFilterRuleID) }
    set { apiService.accountData.setString(newValue, for: .softFilterRuleID, policy: .userIntent) }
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

  convenience init(apiService: APIService, appUpdateService: AppUpdateService = .shared) {
    self.init(apiService: apiService, versionChecks: AppVersionChecks(service: appUpdateService))
  }

  init(apiService: APIService, versionChecks: AppVersionChecks) {
    self.apiService = apiService
    self.siteFilter = SiteFilterViewModel(apiService: apiService)
    self.versionChecks = versionChecks
    inAppPlaybackEnabled = PlaybackPreferences.isInAppPlaybackEnabled
    reloadTrackSettings()
    versionChecks.objectWillChange
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)
    apiService.backendVersionChanges
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)
    siteFilter.objectWillChange
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)
    // 同意或撤回只改变本机的保存状态，不会切换会话。
    activeManager?.objectWillChange
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)

    apiService.mediaServerAvailabilityChanges
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)

    // 账号偏好通过仓库更新时同步刷新设置页展示。
    apiService.accountData.changes(for: [
      .defaultSearchSites, .defaultSubtitleSearchSites, .defaultMediaSearchSource,
      .hardFilterRuleID, .softFilterRuleID, .trackSettings, .skipIntro, .playNextAtCredits, .focusEmphasis,
      .showsLiveTVPage, .simplifySingleSeason, .doubanComments, .doubanRecommendations, .autoSearchNewSubscriptions, .autoRecognizeLibraryItems, .showContinueWatching, .showLatestMedia,
    ])
    .sink { [weak self] ids in
      guard let self else { return }
      // 音轨和字幕偏好缓存在 ViewModel 里，设置页保存或迁移补写文本样式后要重读，只重绘会停在旧值。
      if ids.contains(.trackSettings) { self.reloadTrackSettings() }
      self.objectWillChange.send()
    }
    .store(in: &cancellables)

    // 页面因换号退场时不能加载新账号的音轨和字幕偏好。
    activeManager?.sessions
      .sink { [weak self] session in
        guard let self else { return }
        if session.ownership.credentialRejected == true, self.versionInfo.environmentCredential != nil {
          self.objectWillChange.send()
        }
        let partitionID = self.apiService.accountData.preferencePartitionID
        if self.trackPartitionID != partitionID {
          self.reloadTrackSettings()
          self.reloadPlaybackMemoryStatus()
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
        let edition = settings?.edition ?? .standard
        guard backendVersion != version || versionInfo.edition != edition || versionInfo.environmentCredential != nil
        else { return }
        versionInfo = (version, edition, nil)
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
          versionInfo = (envVersion, MoviePilotEdition(env.APP_EDITION), credential)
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
      if resource != defaultSearchSites {
        apiService.accountData.setIntSet(resource, for: .defaultSearchSites, policy: .maintenance)
      }
      if subtitle != defaultSubtitleSearchSites {
        apiService.accountData.setIntSet(subtitle, for: .defaultSubtitleSearchSites, policy: .maintenance)
      }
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
      // 如果选中的规则 ID 不在列表中，清除选择。
      // 搜索会直接使用保存的规则 ID，因此按显式例外策略清除，不在待核对期间跳过。
      if let selectedHardId = selectedHardFilterRuleId,
        !customFilterRules.contains(where: { $0.id == selectedHardId })
      {
        Logger.warning("[SystemViewModel] 选中的硬规则 \(selectedHardId) 已不存在，清除选择")
        apiService.accountData.setString(nil, for: .hardFilterRuleID, policy: .reconcileActiveFilter)
      }
      if let selectedSoftId = selectedSoftFilterRuleId,
        !customFilterRules.contains(where: { $0.id == selectedSoftId })
      {
        Logger.warning("[SystemViewModel] 选中的软规则 \(selectedSoftId) 已不存在，清除选择")
        apiService.accountData.setString(nil, for: .softFilterRuleID, policy: .reconcileActiveFilter)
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
    apiService.accountData.string(for: .hardFilterRuleID)
  }

  /// 获取当前用户+服务器绑定的软过滤规则 ID
  static func currentSelectedSoftFilterRuleId(apiService: APIService) -> String? {
    apiService.accountData.string(for: .softFilterRuleID)
  }

  /// 获取当前用户+服务器绑定的资源搜索默认站点
  static func currentDefaultSearchSites(apiService: APIService) -> Set<Int> {
    apiService.accountData.intSet(for: .defaultSearchSites)
  }

  /// 获取当前用户+服务器绑定的字幕搜索默认站点
  static func currentDefaultSubtitleSearchSites(apiService: APIService) -> Set<Int> {
    apiService.accountData.intSet(for: .defaultSubtitleSearchSites)
  }

  /// 获取当前用户+服务器绑定的聚合搜索默认来源；nil 表示沿用后端设置。
  static func currentDefaultMediaSearchSource(apiService: APIService) -> MediaSearchSource? {
    apiService.accountData.string(for: .defaultMediaSearchSource)
      .flatMap(MediaSearchSource.init(rawValue:))
  }

  /// 快捷入口与搜索页面共享站点解析规则。页面已经离开时不向新页面发送提示。
  static func defaultSiteQuery(
    for preference: SiteFilterViewModel.Preference, apiService: APIService
  ) async -> SearchSiteScope.Query? {
    guard apiService.accessPolicy.canSearchResources else { return nil }
    let snapshot = apiService.sessionSnapshot()
    let selection = preference == .resource
      ? currentDefaultSearchSites(apiService: apiService) : currentDefaultSubtitleSearchSites(apiService: apiService)
    do {
      let scope = try await apiService.fetchSearchableSites()
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
      return scope.resolve(selection)
    } catch is CancellationError {
      return nil
    } catch {
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
      Logger.error("[SystemViewModel] 加载默认搜索站点失败: \(error)")
      return SearchSiteScope.unavailable.resolve(selection)
    }
  }

  static var shouldDefaultOpenTMDBDetail: Bool {
    UserDefaults.standard.object(forKey: defaultOpenTMDBDetailKey) as? Bool ?? true
  }

  static var shouldPreloadTMDBDetails: Bool {
    guard UserDefaults.standard.object(forKey: preloadTMDBDetailsKey) != nil else {
      return true
    }
    return UserDefaults.standard.bool(forKey: preloadTMDBDetailsKey)
  }
}
