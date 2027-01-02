import Combine
import Foundation
import Observation

/// 一次引导的选择只属于打开面板的登录。完成记录跟随本机版本，设置仍由原来的各个偏好分区保存。
@MainActor @Observable
final class FirstUseGuide: Identifiable {
  nonisolated deinit {}

  /// 记录已完成的引导版本；缺省（`nil`）时新装和老版本升级用户首次打开都会弹出。
  static let completedVersionKey = "firstUseGuideCompletedVersion"
  static let currentVersion = 1

  static func isCompleted(in defaults: UserDefaults) -> Bool {
    defaults.integer(forKey: completedVersionKey) >= currentVersion
  }

  static func markCompleted(in defaults: UserDefaults) {
    defaults.set(currentVersion, forKey: completedVersionKey)
  }

  let api: APIService
  let automatic: Bool
  private let settings: SystemViewModel
  private let credential: UUID
  private let originalServers: MediaServerSelection

  enum EnvironmentState: Equatable { case idle, loading, ready }
  enum Step: String {
    case account = "账号说明"
    case servers = "媒体服务器"
    case disc = "蓝光原盘"
    case detail = "影片详情页"
    case done = "准备就绪"
  }
  enum Detail: String {
    case unified = "统一使用 TMDB 详情页"
    case original = "保留各自的详情页"
  }
  typealias Server = SystemViewModel.MediaServerOption

  private(set) var step: Step
  private(set) var environmentState: EnvironmentState
  private(set) var serverState: SourceCatalogState = .idle
  private(set) var isResolvingAccess = false
  private(set) var environmentRevision = 0
  private(set) var servers: [Server] = []
  private(set) var selection: MediaServerSelection
  private(set) var discMode = PlaybackPreferences.discSearchMode
  private(set) var detail: Detail?
  private(set) var problem: String?

  /// 只需确认登录身份与账号权限即可提前展示第一页，不等待后端版本和服务器列表返回。
  static func available(_ api: APIService) -> Bool {
    api.isValid && api.isLoggedIn && api.session.profileKey != nil
      && api.currentUser?.hasKnownFeaturePermissions == true
      && api.session.ownership.credentialRejected != true
  }

  init(api: APIService, automatic: Bool, versionChecks: AppVersionChecks) {
    self.api = api
    self.automatic = automatic
    credential = api.session.credentialID
    let settings = SystemViewModel(apiService: api, versionChecks: versionChecks)
    self.settings = settings
    originalServers = settings.mediaServerSelection
    selection = settings.mediaServerSelection
    environmentState = api.backendVersion.confirmed != nil ? .ready : .idle
    step = api.canRequestSuperUserEndpoints ? .servers : .account
    // 「默认打开媒体库详情」方向相反。手动重开或升级用户保留已有的自定义组合。
    let unified = [settings.defaultOpenTMDBDetail, settings.preloadTMDBDetails,
      !LibraryMoviePreferences.shared.opensLibraryDetail, settings.doubanCommentsInDetail,
      settings.doubanRecommendationsInDetail]
    if !unified.contains(false) { detail = .unified }
    if !unified.contains(true) { detail = .original }
  }

  var isCurrent: Bool {
    Self.available(api) && api.session.credentialID == credential
  }

  var isCheckingEnvironment: Bool {
    _ = environmentRevision
    return environmentState != .ready
  }

  var isLoadingServers: Bool {
    _ = environmentRevision
    if environmentState != .ready { return true }
    guard canChooseServers else { return false }
    return serverState == .idle || serverState == .loading
  }

  var hasStableStepCount: Bool {
    _ = environmentRevision
    guard environmentState == .ready else { return false }
    if canChooseServers && (serverState == .idle || serverState == .loading) { return false }
    return !isResolvingAccess
  }

  var selected: [Server] { servers.filter { selection.contains($0.name) } }
  var allServersSelected: Bool { !servers.isEmpty && selected.count == servers.count }
  var onlyEnabledServer: Server? {
    guard servers.count == 1, let first = servers.first, originalServers.contains(first.name) else { return nil }
    return first
  }

  var canChooseServers: Bool {
    _ = environmentRevision
    return api.playbackAvailability.canReadMediaRows
  }

  var canChooseDetails: Bool {
    _ = environmentRevision
    return api.accessPolicy.canViewDetails && api.supportsTMDBRecognitionReporting && canChooseServers
  }

  var onlyDirectEmby: Bool {
    !selected.isEmpty && selected.allSatisfy { $0.access == .embyDirect }
  }

  var onlyEmby: Bool {
    !selected.isEmpty && selected.allSatisfy { $0.type.lowercased() == "emby" }
  }

  var offersDisc: Bool {
    _ = environmentRevision
    return api.playbackAvailability.isEnabled() && api.canReadDiscs
      && selected.contains { $0.access == .moviePilot }
  }

  var explainsLibraryDiscSearch: Bool {
    _ = environmentRevision
    if offersDisc { return discMode != .hide }
    // 只用 Emby 直连时不修改查找设置，用户仍可能在「播放」里手动开启过。
    return !selected.isEmpty && api.playbackAvailability.isEnabled() && api.canOfferDiscSearch
      && PlaybackPreferences.discSearchMode == .show
  }

  var canUseResourceOrSubscribeShortcuts: Bool {
    api.accessPolicy.canSubscribe(to: "电影")
      || api.accessPolicy.canSubscribe(to: "电视剧")
      || api.accessPolicy.canSearchResources
  }

  var steps: [Step] {
    var result: [Step] = api.canRequestSuperUserEndpoints ? [] : [.account]
    result.append(.servers)
    if offersDisc { result.append(.disc) }
    if canChooseDetails { result.append(.detail) }
    return result
  }

  var canGoBack: Bool { step != .done && steps.first != step }
  var isLast: Bool { steps.last == step }

  var discIntro: String {
    if onlyEmby {
      return "Emby 里已收录的蓝光原盘可以直接播放。如果硬盘上还有 Emby 未收录的蓝光文件夹（BDMV），可以保留手动查找入口；平时不看原盘可以隐藏。"
    }
    if selected.contains(where: { $0.type.lowercased() == "emby" }) {
      return "Emby 里已收录的蓝光原盘可以直接播放。如果其他媒体库（如 Plex）扫描不到硬盘里的蓝光文件夹（BDMV），可以保留手动查找入口；平时不看原盘可以隐藏。"
    }
    return "像 Plex 等部分媒体服务器无法直接扫描硬盘里的蓝光原盘（BDMV 文件夹）。如果你收藏了蓝光原盘，可以保留手动查找入口；平时只看 MKV、MP4 等普通视频，隐藏后播放菜单更简洁。"
  }

  var serverSummary: String? {
    if serverState == .loaded {
      if servers.isEmpty { return "暂无可用服务器" }
      if selected.isEmpty { return "全部关闭" }
      if selected.count > 3 { return "已启用 \(selected.count) 台" }
      return selected.map(\.displayName).joined(separator: "、")
    }
    return canChooseServers ? "保留原有设置" : nil
  }

  var discSummary: String {
    switch discMode {
    case .automatic: "显示查找入口"
    case .show: "始终显示查找入口"
    case .hide: "已隐藏"
    }
  }

  func refreshEnvironment() {
    guard isCurrent else { return }
    if api.backendVersion.confirmed != nil && environmentState != .ready {
      environmentState = .ready
    }
    environmentRevision += 1
  }

  func loadServers(retry: Bool = false) async {
    guard isCurrent, step != .done else { return }
    if environmentState != .ready || (retry && api.backendVersion.confirmed == nil) {
      environmentState = .loading
      if api.backendVersion.confirmed == nil {
        _ = try? await api.fetchSettings(reusingStartup: !retry)
        guard !Task.isCancelled, isCurrent, step != .done else { return }
      }
      environmentState = .ready
      environmentRevision += 1
    }
    if !canChooseServers {
      if !api.canRequestSuperUserEndpoints, api.playbackAvailability.isEnabled(),
        let proxy = api.adminSessionProxy, proxy.availability == .checking {
        await proxy.prepare()
        guard !Task.isCancelled, isCurrent, step != .done else { return }
        environmentRevision += 1
      }
      return
    }
    guard serverState == .idle || (retry && serverState.failureMessage != nil) else { return }
    serverState = .loading
    await settings.loadMediaServerOptions(forceRefresh: retry || api.playbackServerConfigNeedsRetry)
    guard !Task.isCancelled, isCurrent, step != .done else { return }
    if settings.mediaServerState == .loaded {
      servers = settings.mediaServerOptions
      let needsAccessProbe = !api.canRequestSuperUserEndpoints
        && api.playbackAvailability.isEnabled()
        && (api.adminSessionProxy?.availability == .checking
          || settings.mediaServerOptions.contains(where: { $0.type.lowercased() == "emby" }))
      isResolvingAccess = needsAccessProbe
      serverState = .loaded
      // 先交付可选名单。管理员与直连可能需要额外核实，不阻塞选择。
      updateAccess()
      if needsAccessProbe {
        defer {
          isResolvingAccess = false
          environmentRevision += 1
        }
        await api.adminSessionProxy?.prepare()
        if !Task.isCancelled, isCurrent, step == .account || step == .servers, api.adminSessionProxy?.isReady == true,
          settings.mediaServerOptions.contains(where: { $0.type.lowercased() == "emby" }) {
          _ = try? await api.sessionScope.playbackCoordinator.playbackServerCatalog()
          if !Task.isCancelled { updateAccess() }
        }
      }
    } else {
      serverState = settings.mediaServerState
    }
  }

  func updateAccess() {
    guard isCurrent, serverState == .loaded, step == .servers || step == .account,
      !api.canRequestSuperUserEndpoints else { return }
    let current = api.sessionScope.playbackCoordinator.selectedServerCatalog?.servers ?? []
    servers = settings.mediaServerOptions.map { option in
      var server = option
      if current.contains(where: {
        $0.name == server.name && $0.type == server.type && $0.access == .embyDirect
      }) { server.access = .embyDirect }
      return server
    }
    environmentRevision += 1
  }

  func setServer(_ name: String, enabled: Bool) {
    guard step == .servers, serverState == .loaded, servers.contains(where: { $0.name == name }) else { return }
    selection = selection.setting(name, enabled: enabled)
    problem = nil
  }

  func selectAllServers() {
    guard step == .servers, serverState == .loaded, !servers.isEmpty else { return }
    selection = .all
    problem = nil
  }

  func clearAllServers() {
    guard step == .servers, serverState == .loaded, !servers.isEmpty else { return }
    selection = .disabled
    problem = nil
  }

  func chooseDisc(_ mode: PlaybackPreferences.DiscSearchMode) {
    guard step == .disc, offersDisc else { return }
    discMode = mode
  }

  func chooseDetail(_ choice: Detail) {
    guard step == .detail, canChooseDetails else { return }
    detail = choice
  }

  func back() {
    guard canGoBack else { return }
    problem = nil
    step = steps.prefix { $0 != step }.last ?? .servers
  }

  func advance() {
    guard isCurrent, step != .done else { return }
    if step == .servers && isLoadingServers { return }
    problem = nil
    let flow = steps
    guard let index = flow.firstIndex(of: step) else {
      step = .servers
      return
    }
    if index + 1 < flow.count {
      step = flow[index + 1]
      return
    }
    if selection != originalServers {
      guard serverState == .loaded, settings.mediaServerSelection == originalServers,
        settings.selectMediaServers(selection) else {
        problem = "未能保存媒体服务器选择，请稍后重试。"
        return
      }
    }
    if flow.contains(.disc), discMode != PlaybackPreferences.discSearchMode {
      UserDefaults.standard.set(discMode.rawValue, forKey: PlaybackPreferences.discSearchModeKey)
      api.sessionScope.playbackCoordinator.discSearch.changes.send()
    }
    if flow.contains(.detail), let detail {
      let unified = detail == .unified
      settings.defaultOpenTMDBDetail = unified
      settings.preloadTMDBDetails = unified
      LibraryMoviePreferences.shared.opensLibraryDetail = !unified
      settings.doubanCommentsInDetail = unified
      settings.doubanRecommendationsInDetail = unified
    }
    if let defaults = api.sessionManager?.store.defaults {
      Self.markCompleted(in: defaults)
    }
    step = .done
  }
}
