import Combine
import Foundation
import Observation

/// 一次引导的选择只属于打开面板的登录。完成记录跟随安装，设置仍由原来的各个偏好分区保存。
@MainActor @Observable
final class FirstUseGuide: Identifiable {
  nonisolated deinit {}

  static let pendingKey = "firstUseGuidePending"
  let api: APIService
  let automatic: Bool
  private let settings: SystemViewModel
  private let credential: UUID
  private let originalServers: MediaServerSelection

  enum Step: String { case account = "账号", servers = "媒体服务器", disc = "蓝光原盘", detail = "详情页", done = "设置完成" }
  enum Detail: String { case unified = "统一用 TMDB 详情页", original = "保留各自的详情页" }
  typealias Server = SystemViewModel.MediaServerOption

  private(set) var step: Step
  private(set) var serverState: SourceCatalogState = .idle
  private(set) var servers: [Server] = []
  private(set) var selection: MediaServerSelection
  private(set) var discMode = PlaybackPreferences.discSearchMode
  private(set) var detail: Detail?
  private(set) var problem: String?

  static func available(_ api: APIService) -> Bool {
    api.isValid && api.isLoggedIn && api.session.profileKey != nil
      && api.currentUser?.hasKnownFeaturePermissions == true
      && api.session.ownership.credentialRejected != true && api.backendVersion.confirmed != nil
  }

  init(api: APIService, automatic: Bool, versionChecks: AppVersionChecks) {
    self.api = api
    self.automatic = automatic
    credential = api.session.credentialID
    let settings = SystemViewModel(apiService: api, versionChecks: versionChecks)
    self.settings = settings
    originalServers = settings.mediaServerSelection
    selection = settings.mediaServerSelection
    step = api.canRequestSuperUserEndpoints ? .servers : .account
    // 「默认打开媒体库详情」方向相反。手动重开时保留已有的自定义组合。
    let unified = [settings.defaultOpenTMDBDetail, settings.preloadTMDBDetails,
      !LibraryMoviePreferences.shared.opensLibraryDetail, settings.doubanCommentsInDetail,
      settings.doubanRecommendationsInDetail]
    if !unified.contains(false) { detail = .unified }
    if !unified.contains(true) { detail = .original }
  }

  var isCurrent: Bool {
    Self.available(api) && api.session.credentialID == credential
  }

  var selected: [Server] { servers.filter { selection.contains($0.name) } }
  var onlyEnabledServer: Server? {
    guard servers.count == 1, let first = servers.first, originalServers.contains(first.name) else { return nil }
    return first
  }
  var canChooseServers: Bool { api.playbackAvailability.canReadMediaRows }
  var canChooseDetails: Bool {
    api.accessPolicy.canViewDetails && api.supportsTMDBRecognitionReporting && canChooseServers
  }

  var onlyDirectEmby: Bool {
    !selected.isEmpty && selected.allSatisfy { $0.access == .embyDirect }
  }

  var onlyEmby: Bool {
    !selected.isEmpty && selected.allSatisfy { $0.type.lowercased() == "emby" }
  }

  var offersDisc: Bool {
    api.playbackAvailability.isEnabled() && api.canReadDiscs
      && selected.contains { $0.access == .moviePilot }
  }

  var explainsLibraryDiscSearch: Bool {
    if offersDisc { return discMode != .hide }
    // 只用 Emby 直连时不修改查找设置，用户仍可能在「播放」里手动开启过。
    return !selected.isEmpty && api.playbackAvailability.isEnabled() && api.canOfferDiscSearch
      && PlaybackPreferences.discSearchMode == .show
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
      return "这台电视通过 MoviePilot 连接 Emby。已收录的蓝光原盘可以直接看。如果硬盘上有 BDMV 文件夹，Emby 里却找不到这部影片，还可以手动查找。"
    }
    if selected.contains(where: { $0.type.lowercased() == "emby" }) {
      return "Emby 里已有的蓝光原盘可以直接播放。如果其他媒体库里找不到收藏的原盘，也可以手动查找。"
    }
    return "如果影片目录里有 BDMV 文件夹，就可以试试蓝光原盘播放。即使媒体库没有收录，也可以手动查找。"
  }

  func loadServers(retry: Bool = false) async {
    guard isCurrent, step != .done, canChooseServers,
      serverState == .idle || retry && serverState.failureMessage != nil else { return }
    serverState = .loading
    await settings.loadMediaServerOptions(forceRefresh: retry || api.playbackServerConfigNeedsRetry)
    guard !Task.isCancelled, isCurrent, step != .done else { return }
    if settings.mediaServerState == .loaded {
      servers = settings.mediaServerOptions
      serverState = .loaded
      // 先交付可选名单。管理员与直连可能需要额外核实，不阻塞选择。
      updateAccess()
      if !api.canRequestSuperUserEndpoints, api.playbackAvailability.isEnabled() {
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
  }

  func setServer(_ name: String, enabled: Bool) {
    guard step == .servers, serverState == .loaded, servers.contains(where: { $0.name == name }) else { return }
    selection = selection.setting(name, enabled: enabled)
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
    if step == .servers && canChooseServers && (serverState == .idle || serverState == .loading) { return }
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
    api.sessionManager?.store.defaults.set(false, forKey: Self.pendingKey)
    step = .done
  }
}
