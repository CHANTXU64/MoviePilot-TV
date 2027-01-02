import Foundation

/// 页面跟随 Web 路由。操作和返回数据的范围分别按后端端点判断，不能由页面反推。
struct AccessPolicy {
  private let permissions: UserPermissions
  private let version: BackendVersion
  private let userName: String?

  init(user: Token?, version: BackendVersion) {
    permissions = user?.userPermissions ?? UserPermissions(isAdministrator: false, flags: nil)
    self.version = version
    userName = user?.user_name
  }

  var isAdministrator: Bool { permissions.isAdministrator }

  func allows(_ feature: PermissionFeature) -> Bool { permissions.allows(feature) }

  var canRecommend: Bool { allows(.recommend) }
  var canExplore: Bool { allows(.explore) }
  var canViewDetails: Bool { canExplore }
  var canSearchMedia: Bool { canExplore }
  var canSearchResources: Bool { allows(.resource) }
  var canSearch: Bool { canSearchMedia || canSearchResources }
  var canSubscribe: Bool { permissions.allows(.subscribe) }

  /// v3.4.0 起，新增、修改订阅按正文里的类型校验。列表、分享和维护操作各有自己的权限。
  private var checksOperationPermissions: Bool {
    version.lastConfirmedForCredential == nil || version.supportsReadScope(since: "v3.4.0")
  }

  /// v3.4.2 起，媒体库浏览、查库、收藏、已看、播放和最近入库统一归属独立的 `library` 分类。
  static let libraryPermissionMinimumVersion = "v3.4.2"

  private var hasExplicitLibraryDenial: Bool {
    permissions.flags?.categories[UserPermissionKey.library.rawValue] == false
  }

  /// 明确写明 `library: false`、本凭据已确认达到 v3.4.2，或当前凭据版本待核实时，按 `library` 校验；
  /// 同一凭据已确认低于 v3.4.2（含刷新暂时失败）沿用旧规则。
  private var checksLibraryPermission: Bool {
    hasExplicitLibraryDenial
      || version.lastConfirmedForCredential == nil
      || version.supportsReadScope(since: Self.libraryPermissionMinimumVersion)
  }

  /// 媒体库与播放的严格权限（写操作、最近入库、查库、缺失检查）：
  /// 超级管理员和已显式授予 `library: true` 的账号始终放行；待核实版本时保守拒绝。
  var canAccessLibrary: Bool {
    !checksLibraryPermission || permissions.allows(.library)
  }

  /// 媒体库与播放的读取与目录入口：沿用上次可读版本，保证 `< v3.4.2` 冷启动平稳过渡；
  /// 明确写有 `library: false`、可读版本 >= v3.4.2 或版本未知且未授 `library` 时拒绝。
  var canAccessLibraryForReading: Bool {
    if permissions.allows(.library) { return true }
    if hasExplicitLibraryDenial { return false }
    guard version.readable != nil else { return false }
    return !version.supportsReading(Self.libraryPermissionMinimumVersion)
  }

  /// 明确因缺少 `library` 权限被拒（不含后端过旧或未知版本），用于设置页、引导页和播放错误提示。
  var isLibraryPermissionDenied: Bool {
    guard !permissions.allows(.library) else { return false }
    return hasExplicitLibraryDenial
      || version.supportsReading(Self.libraryPermissionMinimumVersion)
  }

  /// 「媒体库」Tab 入口展示。沿用上次可读版本，避免 `< v3.4.2` 冷启动时先隐藏再跳回；
  /// 明确写有 `library: false` 或可读版本 >= v3.4.2 且未授 `library` 时隐藏。
  var canShowLibraryTab: Bool {
    if permissions.allows(.library) { return true }
    if hasExplicitLibraryDenial { return false }
    if version.readable != nil {
      return !version.supportsReading(Self.libraryPermissionMinimumVersion)
    }
    return true
  }

  func canSubscribe(to type: String?) -> Bool {
    guard canSubscribe else { return false }
    guard checksOperationPermissions else { return true }
    return subscriptionFeature(for: type).map(allows) ?? true
  }

  var canReadSubscriptionCalendar: Bool {
    version.supportsReading(APIService.subscriptionCalendarMinimumVersion)
      && (!checksOperationPermissions || allows(.calendar))
  }

  /// 最近入库：v3.4.2 起按 `library` 分类授权；v3.4.0–v3.4.1 按 `discovery` 分类授权；更早版本无操作权限限制。
  var canReadLatestMedia: Bool {
    if checksLibraryPermission { return permissions.allows(.library) }
    return !checksOperationPermissions || permissions.allows(.discovery)
  }

  /// 查询媒体库是否已入库（`GET /mediaserver/exists`、`/media/status` 入库字段）：
  /// v3.4.2 起只认 `library`；v3.4.0–v3.4.1 认 `discovery`、`search.resource` 或 `subscribe`；更早版本无操作权限限制。
  var canCheckLibraryExists: Bool {
    if checksLibraryPermission { return permissions.allows(.library) }
    return !checksOperationPermissions || permissions.allows(.discovery) || canSearchResources || canSubscribe
  }

  /// 查询媒体库各季缺失状态（`POST /mediaserver/notexists`）：v3.4.2 起要求 `library`，更早版本登录即可。
  var canCheckMissingSeasons: Bool { canAccessLibrary }

  /// 从媒体库直接播放时，补全资料无需探索页入口。单集日程不接受单独的资源搜索权限。
  var canReadEpisodeSchedule: Bool {
    !checksOperationPermissions || permissions.allows(.discovery) || canSubscribe
  }
  var canReadMediaMetadata: Bool { canReadEpisodeSchedule || canSearchResources }

  var canViewShares: Bool { allows(.share) }

  /// v3.4.0 起热门订阅也要求分享权限，返回值仍是普通媒体列表。
  var canReadPopularSubscriptions: Bool { !checksOperationPermissions || canViewShares }

  func canUseExploreSource(_ source: DiscoverSource) -> Bool {
    guard canExplore else { return false }
    switch source {
    case .popular: return canReadPopularSubscriptions
    case .subscriptionShare: return canViewShares
    default: return true
    }
  }

  /// 推荐接口也接收旧货架及插件保存的相对路径，不能只靠当前来源的枚举判断。
  func canReadRecommendation(path: String) -> Bool {
    if canReadPopularSubscriptions { return true }
    return URLComponents(string: path)?.path.split(separator: "/") != ["subscribe", "popular"]
  }

  var canViewMovieSubscriptions: Bool { allows(.movie) }
  var canViewTVSubscriptions: Bool { allows(.tv) }
  var canViewSubscriptions: Bool { canViewMovieSubscriptions || canViewTVSubscriptions }
  var canManageDownloads: Bool { allows(.downloading) }
  var canViewHistory: Bool { allows(.history) }
  var canViewStatus: Bool { isAdministrator || canManageDownloads || canViewHistory }
  var canAddDownload: Bool { canSearchResources || canSubscribe }

  func canViewSubscriptionList(for type: String?) -> Bool {
    subscriptionFeature(for: type).map(allows) ?? false
  }

  private func subscriptionFeature(for type: String?) -> PermissionFeature? {
    switch type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "电影", "movie": .movie
    case "电视剧", "剧集", "tv": .tv
    default: nil
    }
  }

  /// 整理入口按文件管理/历史记录权限开放。后端读目录和提交整理使用不同的功能级权限
  /// （v3.3.5 起 `storage.settings` 要 manage.filemanager，`transfer.history` 只要
  /// manage.history），目录读取失败由 `ReorganizeViewModel` 容忍，不能据此关闭入口。
  func canTransfer(fromHistory: Bool) -> Bool {
    fromHistory ? canViewHistory : allows(.fileManager)
  }

  /// 目的路径匹配在 v2.13.2 仅限超级管理员，v2.14.2 起随整理管理权限开放。
  var canMatchHistoryTarget: Bool {
    canTransfer(fromHistory: true) && version.supportsReading(isAdministrator ? "v2.13.2" : "v2.14.2")
  }

  func canPublish(_ selection: TopShelfSelection?) -> Bool {
    guard canViewDetails else { return false }
    // 关闭展示时仍可在设置读取推荐目录，不请求卡片。
    guard let selection else { return canRecommend }
    guard canReadRecommendation(path: selection.requestPath) else { return false }
    if let exploration = selection.exploration { return canUseExploreSource(exploration.selectedSource) }
    return canRecommend
  }

  enum DownloadScope { case all, own, unavailable }

  /// 旧版 /download/ 要求管理分类。新版才按下载管理、搜索或订阅权限区分任务范围。
  var supportsDownloadPermissionState: Bool { version.supportsReadScope(since: "v3.2.11") }

  var downloads: DownloadScope {
    if isAdministrator { return .all }
    if canManageDownloads { return supportsDownloadPermissionState ? .all : .own }
    return supportsDownloadPermissionState && canAddDownload ? .own : .unavailable
  }

  /// 旧版下载列表可能返回全局任务，订阅进度和下载管理采用相同的本人范围。
  func canViewDownload(userid: String?, username: String?) -> Bool {
    switch downloads {
    case .all: return true
    case .unavailable: return false
    case .own:
      guard let userName, !userName.isEmpty else { return false }
      return userid == userName || username == userName
    }
  }

  enum RuleAccess { case available, pendingVersion, unavailable }

  var ruleAccess: RuleAccess {
    if isAdministrator { return .available }
    guard canSubscribe || canSearchResources else { return .unavailable }
    guard version.lastConfirmedForCredential != nil else { return .pendingVersion }
    return version.supportsReadScope(since: "v3.0.0") ? .available : .unavailable
  }

  var canReadRules: Bool { ruleAccess == .available }

  /// 403 是权限拒绝还是凭据失效，决定要不要恢复登录。v2 令牌失效也返回 403，误判成权限拒绝会让会话无法恢复，
  /// 所以只认本轮确认的版本，不沿用同一凭据的读取范围；反过来误判只是多探测一次。
  var distinguishesForbidden: Bool { version.confirmedSupports("v3.0.0") }

  enum SearchSiteSource: String { case site, legacySite, unverifiedSite, rss, unavailable }

  var searchSiteSource: SearchSiteSource {
    guard canSearchResources else { return .unavailable }
    if version.supportsReadScope(since: "v3.3.5") { return .site }
    // v3.3.5 起纯搜索账号无权读取 RSS。版本未核实时先读 /site/，仅在确认管理权限不足时回退。
    guard version.lastConfirmedForCredential != nil else { return .unverifiedSite }
    return permissions.allows(.manage) ? .legacySite : .rss
  }

  func searchSiteRange(for sites: [Site]) -> SearchSiteScope.Range {
    // SiteOption 仅含 id、name 和 is_active。v3.3.5 起的精简列表无法确认完整配置，
    // 因此一次空结果无法证明所有站点都已删除。更早的 /site/ 要求管理权限并返回完整配置，空列表表示没有站点。
    let hasConfiguration = sites.contains {
      $0.is_active?.value == false || $0.domain != nil || $0.url != nil
    }
    switch searchSiteSource {
    case .site:
      return allows(.site) && hasConfiguration ? .all : .enabled
    case .legacySite:
      return (sites.isEmpty ? allows(.site) : hasConfiguration) ? .all : .enabled
    case .unverifiedSite: return .enabled
    case .rss, .unavailable:
      return .unavailable
    }
  }
}
