import Combine
import CryptoKit
import Foundation
import SwiftUI

/// 一次 Top Shelf 深链的处理结果。
nonisolated enum TopShelfURLOpening: Equatable {
  /// 不是本 App 的 Top Shelf 链接。
  case unrecognized
  /// 已接收并进入交接。
  case accepted
  /// 当前账号打不开，要告诉用户原因。
  case rejected(TopShelfNavigationRejection)
  /// 贵弹窗占着，按设计放弃，不打断用户正在进行的订阅/Fork。
  case interrupted
}

/// 最近一次没能打开的外部入口。带 UUID，重复事件也能被 `onChange` 观察到。
nonisolated struct TopShelfRejectionSignal: Equatable {
  let id = UUID()
  let rejection: TopShelfNavigationRejection
}

@MainActor
class ContentViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  private static let backendVersionAcknowledgementsKey = "acknowledgedBackendVersionWarnings"
  private static let updateAcknowledgementsKey = "acknowledgedCompatibilityUpdates"

  enum Tab: Int, Equatable, Hashable {
    case home = 0
    case recommend = 1
    case explore = 2
    case search = 3
    case status = 4
    case system = 5
    case subscriptions = 6
    case liveTV = 7
  }

  @Published var isLoggedIn = false
  @Published var isPreparingStartupSession = false
  @Published var backendVersionWarning: BackendVersionWarning?
  @Published private(set) var pendingBackendVersionWarning: BackendVersionWarningPresentation?
  @Published private var checkedConnection: CompatibilityUpdateNotice.Connection?
  @Published private var updateNotice: CompatibilityUpdateNotice?
  @Published var accountPermissionWarning: AccountPermissionWarning?
  @Published var trialTrackingStopped = false
  @Published var remindsServerBinding = false
  @Published var firstUseGuide: FirstUseGuide?
  @Published private(set) var currentUser: Token?
  @Published private(set) var sessionInstanceID: UUID
  /// 根视图就要换成另一个画面。必须在重绘之前同步发出，`ScreenHold` 才截得到旧画面。
  let rootWillChange = PassthroughSubject<Void, Never>()
  @Published private(set) var topShelfRoute: PendingTopShelfRoute?
  @Published private(set) var isOpeningTopShelf = false
  /// 其他页面请求打开的设置子页（如空页面的「打开设置」）；设置页取走后清空。
  @Published var pendingSettingsPage: SystemSettingsPage?
  /// 设置页打开的添加账号、重新登录表单。登录成功会按新账号重建主界面，表单放在根视图上才不会跟着重置成空白。
  @Published var accountForm: AccountFormRequest?
  /// 最近一次没能打开的外部入口；`ContentView` 观察它来提示用户。
  @Published private(set) var topShelfRejection: TopShelfRejectionSignal?
  @Published private(set) var recommendNavigation: ImageNavigationCoordinator
  @Published private(set) var exploreNavigation: ImageNavigationCoordinator
  @Published var selectedTab: Tab = .home

  private var apiService: APIService { sessionManager.current }
  var focusEmphasisEnabled: Bool { sessionManager.focusEmphasisEnabled }
  let sessionManager: SessionManager
  /// 直播源所有账号共用，换账号时不重建。
  let liveTV: LiveTVStore
  private let warningDefaults: UserDefaults
  let versionChecks: AppVersionChecks
  private var appVersion: String { versionChecks.appVersion }
  private let compatibilityRegistry: BackendCompatibilityRegistry
  private var cancellables = Set<AnyCancellable>()
  /// 权限变化后仍可打开的主屏入口，等新导航栈就绪再续接。
  private var deferredRehandoffRoute: PendingTopShelfRoute?
  private var observedCredential: UUID?
  private var bindingReminderTask: Task<Void, Never>?
  @Published private(set) var startupRequest: UUID?
  private var didPrepareStartup = false
  private var isRefreshingStartupSession = false
  private var backendVersionCheckKey: BackendVersionCheckKey?
  private var backendVersionWarningBaseURL: String?
  private var lastAccountPermissionWarningKey: AccountPermissionWarningKey?
  /// Top Shelf 交接的硬超时。`didPresent` 要等目标页呈现、焦点进了目标页才触发，依赖 UIViewController 的
  /// appear 回调，冷启动首次建栈时可能永远不触发，不能让 `isOpeningTopShelf` 无限期保持为真。
  private var topShelfOpeningWatchdog: Task<Void, Never>?
  /// 硬超时时长，只在场景激活期间计时（见 `scenePhaseDidChange`）。只是兜底：太短会在焦点进目标页之前
  /// 就结束交接，焦点停在 Tab 栏上，这时按 Menu 会退出 App。
  static let topShelfOpeningTimeout: Duration = .milliseconds(2500)
  /// 能打开却一直等不到弹窗关闭时，最多等这么久就放弃，免得之后突然跳走，也免得卡住下一次点击。
  static let topShelfBlockedTimeout: Duration = .seconds(5)
  /// 场景是否激活，由 `ContentView` 同步。未激活时目标页呈现不了、也拿不到焦点，硬超时不能计时。
  private var isSceneActive = false
  private var hasBeenActive = false
  /// 交接推进口的日志去重：轮询每帧都会走到这里，同一入口的同一状态只记一次。
  private var lastTopShelfHandoffLog: (routeID: UUID, message: String)?

  init(
    manager: SessionManager,
    liveTV: LiveTVStore? = nil,
    warningDefaults: UserDefaults = .standard,
    appVersion: String = AppVersionInfo.currentAppVersion(),
    compatibilityRegistry: BackendCompatibilityRegistry = .current,
    appUpdateService: AppUpdateService = .shared
  ) {
    self.sessionManager = manager
    self.liveTV = liveTV ?? LiveTVStore(manager: manager)
    let apiService = manager.current
    self.warningDefaults = warningDefaults
    self.compatibilityRegistry = compatibilityRegistry
    versionChecks = AppVersionChecks(appVersion: appVersion, service: appUpdateService)
    recommendNavigation = ImageNavigationCoordinator(apiService: apiService)
    exploreNavigation = ImageNavigationCoordinator(apiService: apiService)
    // 初始状态
    isLoggedIn = apiService.isLoggedIn
    // 已有持久化会话时，首帧先挡住主界面，等待权威用户信息恢复完成。
    isPreparingStartupSession = apiService.isLoggedIn
    currentUser = apiService.currentUser
    sessionInstanceID = apiService.session.instanceID
    selectedTab = Self.resolvedSelectedTab(
      .home, visibleTabs: Self.visibleTabs(for: currentUser, backendVersion: apiService.backendVersion))
    updateAccountPermissionWarning(for: currentUser)

    versionChecks.objectWillChange
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)

    sessionManager.accountUpdates
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)

    sessionManager.notifications(.episodeTrialTrackingStopped)
      .sink { [weak self] _ in self?.trialTrackingStopped = true }
      .store(in: &cancellables)

    sessionManager.signedIn
      .sink { [weak self] in self?.remindServerBinding(on: $0) }
      .store(in: &cancellables)

    sessionManager.$current
      .map { $0.accountData.changes(for: [.focusEmphasis, .showsLiveTVPage]) }
      .switchToLatest()
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    sessionManager.$current
      .map(\.backendVersionChanges)
      .switchToLatest()
      .sink { [weak self] _ in
        guard let self else { return }
        self.objectWillChange.send()
        let resolved = Self.resolvedSelectedTab(self.selectedTab, visibleTabs: self.visibleTabs)
        if self.selectedTab != resolved { self.selectedTab = resolved }
      }
      .store(in: &cancellables)

    // 单一会话权威：登录、登出、换账号、切服与权限变化都从同一原子状态发布。
    sessionManager.sessions
      .sink { [weak self] session in
        guard let self else { return }
        if self.sessionInstanceID != session.instanceID || self.isLoggedIn != (session.token != nil) {
          self.rootWillChange.send()
        }
        let wasPreparingStartup = self.isPreparingStartupSession
        if self.startupRequest != self.sessionManager.restorationRequest {
          self.startupRequest = self.sessionManager.restorationRequest
          self.isPreparingStartupSession = true
          self.didPrepareStartup = false
          self.isRefreshingStartupSession = false
        }
        let sessionChanged = self.sessionInstanceID != session.instanceID
        // 旧 token 离线进入设置后首次补齐编号，连接页随旧实例拆除，新实例回设置首页。
        let returnToSettings = self.selectedTab == .system && self.isLoggedIn
          && (self.currentUser?.user_id ?? 0) <= 0 && session.profileKey != nil
          && !self.sessionManager.manualSwitch
        let credentialChanged = self.observedCredential != session.credentialID
        if let guide = self.firstUseGuide, sessionChanged || credentialChanged || !guide.isCurrent {
          self.firstUseGuide = nil
        }
        self.observedCredential = session.credentialID
        self.isLoggedIn = session.token != nil
        self.currentUser = session.currentUser
        self.sessionInstanceID = session.instanceID
        // 已完成的交接随旧导航栈一起结束：先清理再判有效性，
        // 否则换账号会为一个早已结束的入口报过期、触发货架重建和提示。
        if sessionChanged {
          self.liveTV.accountDidChange()
          self.trialTrackingStopped = false
          self.bindingReminderTask?.cancel()
          self.remindsServerBinding = false
          // 同服换票也可能更换客户端，服务器版本提示沿用到本轮设置返回。
          if (self.backendVersionWarningBaseURL ?? self.pendingBackendVersionWarning?.baseURL) != session.baseURL {
            self.resetBackendVersionCheck()
          }
          self.pendingSettingsPage = nil
          // 账号核对完之前显示的详情只是先让用户看着：核对后要重新登录，或权限变了要重建主界面，还得接着打开它。
          if wasPreparingStartup, let route = self.topShelfRoute,
            self.navigation(for: route.targetTab).topEntryID == route.id
          {
            self.isOpeningTopShelf = true
          }
          if !self.isOpeningTopShelf {
            self.topShelfRoute = nil
          } else if let route = self.topShelfRoute,
            self.isTopShelfHandoffCoveredByChildPage(route)
          {
            // 入口已被子页面覆盖：交接在语义上已经结束，只是还没等到 `didPresent`/看门狗。
            // 按已完成的交接处理：不在新栈里重新打开用户已经离开的卡片；
            // 导航栈随后整棵换掉，Tab 和其他换会话一样回到首页。
            self.endTopShelfPresentation(id: route.id)
          } else if let route = self.topShelfRoute {
            // 选好账号、重新登录或权限变化都会让整个导航栈重建，用户要看的还是这部片。
            // 这里同步换掉入口 id，待新栈就绪再入栈，否则旧页面的回调可能先结束这次交接。
            let renewed = route.renewed(for: self.visibleTabs)
            self.topShelfRoute = renewed
            self.deferredRehandoffRoute = renewed
            // 原来的计时是给旧页面的：等登录时不计时，能打开时重新计满。
            self.startTopShelfOpeningWatchdog()
          }
        }
        if let route = self.topShelfRoute, self.disposition(for: route) == .discard {
          self.dropTopShelfOpening(self.denialReason)
        }
        if sessionChanged {
          self.recommendNavigation.retire()
          self.exploreNavigation.retire()
          // sessions 在客户端安装完毕后发布。两个新栈必须绑定新作用域的预载器，
          // 挂在旧作用域上的任务会随旧栈一起取消。
          self.recommendNavigation = ImageNavigationCoordinator(apiService: self.apiService)
          self.exploreNavigation = ImageNavigationCoordinator(apiService: self.apiService)
          if self.deferredRehandoffRoute != nil {
            Task { @MainActor [weak self] in self?.performDeferredRehandoff() }
          }
        }
        self.selectedTab = Self.resolvedSelectedTab(
          sessionChanged ? (self.topShelfRoute?.targetTab ?? (returnToSettings ? .system : .home)) : self.selectedTab,
          visibleTabs: self.visibleTabs
        )
        let profileIdentity = session.currentUser.map {
          Self.accountProfileIdentity(
            for: $0,
            baseURL: session.baseURL,
            profileKey: session.profileKey
          )
        }
        self.updateAccountPermissionWarning(
          for: session.currentUser,
          profileIdentity: profileIdentity
        )
        if session.token == nil {
          self.resetBackendVersionCheck()
        }
        if credentialChanged, session.token != nil, self.didPrepareStartup, !self.isRefreshingStartupSession {
          self.scheduleSettingsRefresh(checkBackendVersion: true)
        }
      }
      .store(in: &cancellables)

    // 基础设置也可能由后台补核或设置页重查发布。只用本轮确认的版本，不用冷启动时恢复的历史值。
    sessionManager.$current
      .map { client in
        client.$settings.map { settings in
          CompatibilityUpdateNotice.Connection(client.session, edition: settings?.edition ?? .standard)
        }
      }
      .switchToLatest()
      .sink { [weak self] connection in
        guard let self, checkedConnection != connection else { return }
        if updateNotice != nil { updateNotice = nil }
        checkedConnection = connection
      }
      .store(in: &cancellables)

    // 监听应用进入前台 -> 如果已登录则刷新设置
    NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
      .sink { [weak self] _ in
        guard let self, self.isLoggedIn, self.didPrepareStartup,
          !self.isRefreshingStartupSession
        else { return }
        self.checkedConnection = nil
        self.updateNotice = nil
        self.scheduleSettingsRefresh(checkBackendVersion: false)
      }
      .store(in: &cancellables)
  }

  func logout() {
    sessionManager.logout()
  }

  var canOpenGuide: Bool {
    !isPreparingStartupSession && !isOpeningTopShelf && !sessionManager.awaitsLaunchSelection
      && !sessionManager.manualSwitch && accountForm == nil && FirstUseGuide.available(apiService)
  }

  var offersFirstUseGuide: Bool {
    sessionManager.retainsAccounts
      && !FirstUseGuide.isCompleted(in: sessionManager.store.defaults)
      && canOpenGuide && topShelfRoute == nil
  }

  /// 首次自动引导待弹出或正在进行时，暂缓挂载底层各 Tab，避免选好常用服务器前首页先拉一轮全部服务器。
  /// 手动从设置重开引导时不卸载底层设置页。
  var defersHomeForFirstUseGuide: Bool {
    offersFirstUseGuide || firstUseGuide?.automatic == true
  }

  func openGuide(automatic: Bool) {
    guard firstUseGuide == nil, canOpenGuide, !automatic || offersFirstUseGuide else { return }
    firstUseGuide = FirstUseGuide(api: apiService, automatic: automatic, versionChecks: versionChecks)
  }

  func acknowledgeGuideNotices(_ guide: FirstUseGuide) {
    guard guide === firstUseGuide, guide.isCurrent, guide.step == .account || guide.step == .done else { return }
    if let warning = accountPermissionWarning { acknowledgeAccountPermissionWarning(warning) }
    remindsServerBinding = false
  }

  /// 没绑定也能播放和保存进度，只是 MP 会把进度记到同名用户、配置里的用户或管理员名下。
  /// 只在普通账号登录后提醒一次。已经绑定过任意一台的人知道在哪里绑定，不再提醒。
  private func remindServerBinding(on service: APIService) {
    guard !service.canRequestSuperUserEndpoints, service.playbackAvailability.isSupported,
      PlaybackPreferences.isInAppPlaybackEnabled else { return }
    bindingReminderTask = Task { [weak self] in
      let bindings = try? await SessionOperation.$isBackground.withValue(true) { try await service.fetchMediaServerBindings() }
      guard let entries = bindings, !Task.isCancelled,
        let self, service.isValid, self.apiService === service else { return }
      self.remindsServerBinding = entries.contains { $0.binding.status == .unbound }
        && !entries.contains { $0.binding.isPersonal }
    }
  }

  #if TESTING
    var bindingReminderTaskForTesting: Task<Void, Never>? { bindingReminderTask }
  #endif

  var compatibilityConnection: CompatibilityUpdateNotice.Connection? {
    guard !isPreparingStartupSession, let connection = checkedConnection,
      connection == CompatibilityUpdateNotice.Connection(apiService.session, edition: apiService.backendEdition),
      connection.backendVersion >= compatibilityRegistry.minimumVersion
    else { return nil }
    return connection
  }

  var compatibilityUpdateNotice: CompatibilityUpdateNotice? {
    guard let updateNotice, updateNotice.connection == compatibilityConnection,
      versionChecks.compatibilityUpdate(for: updateNotice.connection.backendVersion) == updateNotice.updateVersion
    else { return nil }
    return updateNotice
  }

  func checkCompatibilityUpdate(for connection: CompatibilityUpdateNotice.Connection) async {
    guard !Task.isCancelled, connection == compatibilityConnection else { return }
    await versionChecks.refreshIfNeeded()
    guard !Task.isCancelled, connection == compatibilityConnection else { return }
    let notice = versionChecks.confirmedUpdate(for: connection.backendVersion).map {
      CompatibilityUpdateNotice(connection: connection, appVersion: appVersion, updateVersion: $0)
    }
    let acknowledged = warningDefaults.stringArray(forKey: Self.updateAcknowledgementsKey) ?? []
    let pending = notice.flatMap { acknowledged.contains(updateAcknowledgementID($0)) ? nil : $0 }
    if updateNotice != pending { updateNotice = pending }
  }

  private func updateAcknowledgementID(_ notice: CompatibilityUpdateNotice) -> String {
    let key = "\(apiService.baseURL)|\(notice.appVersion)|\(notice.connection.backendVersion)|\(notice.updateVersion)"
    return Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
  }

  func acknowledgeCompatibilityUpdate(_ notice: CompatibilityUpdateNotice) {
    guard notice == compatibilityUpdateNotice else { return }
    var ids = warningDefaults.stringArray(forKey: Self.updateAcknowledgementsKey) ?? []
    ids.append(updateAcknowledgementID(notice))
    warningDefaults.set(ids, forKey: Self.updateAcknowledgementsKey)
    updateNotice = nil
  }

  var backendVersionWarningPresentation: BackendVersionWarningPresentation? {
    backendVersionWarning.map {
      BackendVersionWarningPresentation(warning: $0, baseURL: backendVersionWarningBaseURL)
    }
  }

  func acknowledgeBackendVersionWarning(_ presentation: BackendVersionWarningPresentation) {
    if let baseURL = presentation.baseURL {
      var acknowledgements = backendVersionAcknowledgements()
      var warningIDs = Set(acknowledgements[baseURL] ?? [])
      warningIDs.insert(presentation.warning.id)
      acknowledgements[baseURL] = warningIDs.sorted()
      warningDefaults.set(acknowledgements, forKey: Self.backendVersionAcknowledgementsKey)
    }
    if backendVersionWarning == presentation.warning,
      backendVersionWarningBaseURL == presentation.baseURL
    {
      clearPresentedBackendVersionWarning()
    }
  }

  private func clearPresentedBackendVersionWarning() {
    backendVersionWarning = nil
    backendVersionWarningBaseURL = nil
  }

  func presentPendingBackendVersionWarning() {
    guard backendVersionWarning == nil, let pending = pendingBackendVersionWarning else { return }
    pendingBackendVersionWarning = nil
    guard let baseURL = pending.baseURL,
      currentBackendVersionCheckKey().baseURL == baseURL,
      isLoggedIn
    else { return }
    presentBackendVersionWarning(pending.warning, baseURL: baseURL)
  }

  var canPresentContent: Bool {
    isLoggedIn && (!isPreparingStartupSession || topShelfRoute.map {
      navigation(for: $0.targetTab).topEntryID == $0.id
    } == true)
  }

  /// 还在核对账号，主界面和登录界面都不能显示。
  var isAwaitingRoot: Bool { isPreparingStartupSession && !canPresentContent }

  func disposition(for route: PendingTopShelfRoute) -> TopShelfNavigationDisposition {
    TopShelfNavigationPolicy.disposition(
      isPreparingStartupSession: isPreparingStartupSession,
      isLoggedIn: isLoggedIn,
      canViewDetails: AccessPolicy(user: currentUser, version: apiService.backendVersion).canViewDetails
    )
  }

  /// 账号资料还没读到时不知道有没有权限，不能说成没有权限。
  private var denialReason: TopShelfNavigationRejection {
    currentUser == nil ? .accountUnavailable : .detailAccessDenied
  }

  /// 有效外部入口先占住路由并取消打开着的弹窗。贵弹窗（订阅编辑/Fork）开着时入口在到达时就被放弃
  /// （见 `handleTopShelfURL`），走不到这里。
  func prepareTopShelfRoute(_ route: PendingTopShelfRoute) {
    guard disposition(for: route) != .discard, topShelfRoute?.id != route.id else { return }
    Logger.debug(
      "[TopShelf] 接收外部入口：目标 Tab \(route.targetTab)，来源 \(route.payload.entryOrigin.rawValue)，"
        + "启动准备中 \(isPreparingStartupSession)")
    topShelfRoute = route
    isOpeningTopShelf = true
    startTopShelfOpeningWatchdog()
    clearBackendVersionWarning()
    accountPermissionWarning = nil
    if isLoggedIn { apiService.sessionScope.playbackCoordinator.stopForExternalNavigation() }
    NotificationCenter.default.post(
      name: .imageNavigationPresentationWillReset, object: apiService)
  }

  /// 场景未激活时只取消旧计时、不开始新的，等 `scenePhaseDidChange(.active)` 再开始。
  /// 等用户选账号、等启动核对都不计时。
  private func startTopShelfOpeningWatchdog() {
    topShelfOpeningWatchdog?.cancel()
    topShelfOpeningWatchdog = nil
    guard isSceneActive, let route = topShelfRoute, disposition(for: route) != .wait else { return }
    let timeout = needsTopShelfResume ? Self.topShelfBlockedTimeout : Self.topShelfOpeningTimeout
    topShelfOpeningWatchdog = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard let self, !Task.isCancelled else { return }
      self.topShelfOpeningWatchdog = nil
      guard self.isOpeningTopShelf, let route = self.topShelfRoute else { return }
      if self.needsTopShelfResume {
        self.dropTopShelfOpening(.timedOut)
      } else {
        self.finishTopShelfOpening(id: route.id)
      }
    }
  }

  /// 场景阶段变化。深链常在后台就到达并入栈，目标页要等前台激活后才能呈现、取得焦点：
  /// 硬超时只在激活期间计时，离开激活就停掉，回到激活时正在交接的入口重新计满。
  /// 后台的时间不能算进去，否则计时可能抢在激活回调之前结束交接，焦点还停在 Tab 栏。
  func scenePhaseDidChange(_ phase: ScenePhase) {
    // 停在选账号或登录页时离开 App，等着打开的片子随之作废，下次进来不再突然跳过去。
    // 冷启动的第一个阶段就是后台，那时卡片可能刚送到，不能算离开。
    if phase == .background, hasBeenActive, !isLoggedIn { endTopShelfPresentation() }
    isSceneActive = phase == .active
    if isSceneActive { hasBeenActive = true }
    guard isSceneActive else {
      topShelfOpeningWatchdog?.cancel()
      topShelfOpeningWatchdog = nil
      return
    }
    guard isOpeningTopShelf, topShelfRoute != nil else { return }
    // 回前台时补一次：换栈或启动校验挂起的入口这时可能已经可以入栈了。
    advanceTopShelfHandoff()
    if isOpeningTopShelf { startTopShelfOpeningWatchdog() }
  }

  /// 深链到达即解析并交接，不等待场景激活：让 TabView 首次挂载就停在入口所属 Tab，
  /// 避免先以媒体库挂载、交接后再被 TabView 回写媒体库造成"详情→媒体库→详情"弹回。
  /// 例外：贵弹窗（订阅编辑/Fork）呈现中时直接取消本次跳转——不打断用户工作，也不留
  /// PresentationReadyAction 监听（其 30fps endEditing 会关掉用户正在输入的键盘）。
  /// 代价是激活瞬间焦点会先闪一下 Tab 栏（已接受的已知限制）；激活转场先展示后台旧帧也盖不住。
  @discardableResult
  func handleTopShelfURL(
    _ url: URL, router: TopShelfNavigationRouter
  ) -> TopShelfURLOpening {
    guard router.handle(url), let route = router.pendingRoute?.targeting(visibleTabs)
    else { return .unrecognized }
    // 入口交给 ViewModel 之后它就是唯一一份意图：立刻消费路由事件。
    // 否则启动完成/弹窗就绪回调会各自再入栈一次，把已经建好的详情生命周期重建掉。
    router.consume(id: route.id)
    if CostlyModalPresentation.isPresenting {
      Logger.warning("[TopShelf] 贵弹窗呈现中，放弃本次外部入口")
      return .interrupted
    }
    guard disposition(for: route) != .discard else {
      let reason = denialReason
      Logger.warning("[TopShelf] 当前账号打不开详情，放弃外部入口：\(reason.rawValue)")
      topShelfRejection = TopShelfRejectionSignal(rejection: reason)
      return .rejected(reason)
    }
    prepareTopShelfRoute(route)
    advanceTopShelfHandoff()
    return .accepted
  }

  /// 按当前会话与呈现状态决定这个入口的去向。入栈只发生在这里：
  /// `.wait` 保留意图不入栈，`.discard` 清状态并上报，`.open/.preview` 才真正压栈。
  func acceptTopShelfRoute(_ route: PendingTopShelfRoute) -> TopShelfNavigationDisposition {
    let disposition = disposition(for: route)
    switch disposition {
    case .open, .preview:
      prepareTopShelfRoute(route)
      pushTopShelfEntry(route)
    case .wait:
      // 还没选好账号，或启动核对完才知道能不能看：保留意图，等条件成熟后由推进口再入栈。
      prepareTopShelfRoute(route)
    case .discard:
      if topShelfRoute?.id == route.id { cancelTopShelfOpening() }
      dropTopShelfOpening(denialReason)
    }
    return disposition
  }

  /// 唯一的入栈动作：替换目标栈路径、发布 Tab 选择、重新计时看门狗。
  /// 幂等：任何入口重复推进都不能重建已经建好的详情生命周期（`openExternal` 会释放旧栈再 prepare）。
  private func pushTopShelfEntry(_ route: PendingTopShelfRoute) {
    guard !navigation(for: route.targetTab).containsEntry(id: route.id) else { return }
    // 冷启动只用原卡片预览，允许加载时才按核对后的账号和版本选择详情。
    let opening = isPreparingStartupSession
      ? MediaActionHandler.DetailOpening(media: route.media)
      : MediaActionHandler.detailOpening(for: route.media, using: apiService)
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      navigation(for: route.targetTab).openExternal(
        route.navigationEntry(for: opening.media), startsMediaLoad: !isPreparingStartupSession,
        sourcePosterSources: MediaDetailPlaceholderImage.posterSources(
          for: route.media, explicitPosterURL: route.localPosterURL, using: apiService),
        resolveTarget: opening.resolveTarget)
      selectedTab = route.targetTab
    }
    // .wait 期间看门狗可能已过期；真正入栈后重新计时，兜底首次建栈不触发 appear 的情况。
    startTopShelfOpeningWatchdog()
  }

  /// 切到设置并直接打开指定子页。
  func openSettings(_ page: SystemSettingsPage) {
    pendingSettingsPage = page
    selectedTab = .system
  }

  func navigation(for tab: Tab) -> ImageNavigationCoordinator {
    precondition(tab == .recommend || tab == .explore)
    return tab == .explore ? exploreNavigation : recommendNavigation
  }

  func finishTopShelfOpening(id: UUID) {
    guard let route = topShelfRoute, route.id == id else { return }
    topShelfOpeningWatchdog?.cancel()
    topShelfOpeningWatchdog = nil
    deferredRehandoffRoute = nil
    isOpeningTopShelf = false
    lastTopShelfHandoffLog = nil
    // 超时兜底结束时 Tab 可能还被回写着（见 `topShelfTabSelectionDidChange`），再校正一次；
    // 入口被子页面覆盖时用户已经自己往下走了，不能再把 Tab 拉回来。
    if navigation(for: route.targetTab).topEntryID == route.id {
      correctSelectedTabToTopShelfTarget()
    }
  }

  /// Tab 选择变了。Top Shelf 交接期间（入口已入栈、还没交接完）TabView 会在冷启动或回前台时自己把选择
  /// 回写成上次的 Tab，这不是用户切走：立刻校正回入口所属 Tab，否则目标栈不在前台，详情页出现不了、
  /// 也拿不到焦点，焦点一直停在 Tab 栏上。交接完成后再切走才算用户离开入口。
  func topShelfTabSelectionDidChange(to tab: Tab) {
    guard let route = topShelfRoute, tab != route.targetTab else { return }
    guard isOpeningTopShelf else {
      endTopShelfPresentation()
      return
    }
    // 入口被子页面覆盖：用户已经自己往下走并切走了 Tab，交接到此结束，且不能再把 Tab 抢回来。
    if isTopShelfHandoffCoveredByChildPage(route) {
      endTopShelfPresentation(id: route.id)
      return
    }
    guard navigation(for: route.targetTab).topEntryID == route.id else { return }
    correctSelectedTabToTopShelfTarget()
  }

  /// 选中入口所属 Tab；目标 Tab 可能因权限变化不可见，按可见集合解析。
  private func correctSelectedTabToTopShelfTarget() {
    guard let route = topShelfRoute else { return }
    let target = Self.resolvedSelectedTab(route.targetTab, visibleTabs: visibleTabs)
    if selectedTab != target {
      selectedTab = target
    }
  }

  func cancelTopShelfOpening() {
    if let route = topShelfRoute {
      let navigation = navigation(for: route.targetTab)
      if navigation.topEntryID == route.id { navigation.resetDetailHistory() }
    }
    endTopShelfPresentation()
  }

  /// 撤销进行中的外部入口并告诉用户。
  /// 只清 route 不清交接状态会留下永久 `isOpeningTopShelf`，只清状态不留 route 会永久卡住看门狗。
  private func dropTopShelfOpening(_ rejection: TopShelfNavigationRejection) {
    Logger.warning("[TopShelf] 撤销进行中的外部入口：\(rejection.rawValue)")
    endTopShelfPresentation()
    topShelfRejection = TopShelfRejectionSignal(rejection: rejection)
  }

  /// 等本次会话通知里的换栈和 Tab 选择都完成，再推进尚未呈现的主屏入口。
  private func performDeferredRehandoff() {
    guard let route = deferredRehandoffRoute else { return }
    deferredRehandoffRoute = nil
    rehandOffTopShelfRoute(route)
  }

  /// 排队期间用户可能已返回，或新的主屏点击已经接管，只能推进原先约定的入口。
  private func rehandOffTopShelfRoute(_ route: PendingTopShelfRoute) {
    guard isOpeningTopShelf, topShelfRoute?.id == route.id else { return }
    Logger.debug("[TopShelf] 账号已就绪，在新栈里继续打开外部入口")
    advanceTopShelfHandoff()
  }

  /// 已接受、但还没入栈：启动校验未完成（`.wait`）或安全弹窗正在呈现时先挂起。
  /// 只要它成立，`ContentView` 的呈现就绪回调就会继续驱动推进口。
  var needsTopShelfResume: Bool {
    guard isOpeningTopShelf, let route = topShelfRoute else { return false }
    return !navigation(for: route.targetTab).containsEntry(id: route.id)
  }

  /// 挂起的入口要不要逐帧等呈现就绪。启动校验期间只能 `.wait` 的入口不用轮询：
  /// 每帧推进都只会得到 `.wait`，校验结束时 `ContentView` 会主动推进一次。
  var needsTopShelfResumePolling: Bool {
    guard needsTopShelfResume, let route = topShelfRoute else { return false }
    return disposition(for: route) != .wait
  }

  /// 用户已从主屏目标进入子页时，交接已经完成，即使目标页的 `didPresent` 还没到。
  /// 看门狗、Tab 回写和换栈都要据此收尾，不能把用户拉回被盖住的页面。
  private func isTopShelfHandoffCoveredByChildPage(_ route: PendingTopShelfRoute) -> Bool {
    let navigation = navigation(for: route.targetTab)
    return navigation.containsEntry(id: route.id) && navigation.topEntryID != route.id
  }

  /// 交接的唯一推进口：深链到达、启动完成、会话换栈、弹窗关闭都走这里。
  /// 由它统一决定等待（保留意图）、入栈（同一次点击只入一次）和放弃（清状态）。
  func advanceTopShelfHandoff() {
    guard isOpeningTopShelf, let route = topShelfRoute else { return }
    let navigation = navigation(for: route.targetTab)
    guard !navigation.containsEntry(id: route.id) else {
      let coveredByChildPage = isTopShelfHandoffCoveredByChildPage(route)
      logTopShelfHandoff(
        route.id,
        coveredByChildPage ? "入口被子页面覆盖，交接完成" : "入口已在栈顶，等待目标页呈现")
      // 入口还在栈里但已经被子页面覆盖：交接已经完成，不能一直等 `didPresent`。
      if coveredByChildPage { finishTopShelfOpening(id: route.id) }
      return
    }
    // 订阅/Fork 这类贵弹窗：和深链入口同一条规则，直接放弃，不打断用户正在做的工作。
    guard !isTopShelfHandoffBlockedByCostlyModal else {
      abandonTopShelfHandoffForCostlyModal()
      return
    }
    // 安全弹窗或转场中：挂起，等呈现就绪回调再推进，不能往转场里塞详情。
    if let modal = PresentationReadyAction.firstPresentedModal() {
      logTopShelfHandoff(route.id, "等待弹窗关闭后再入栈：\(PresentationReadyAction.describing(modal))")
      if topShelfOpeningWatchdog == nil { startTopShelfOpeningWatchdog() }
      return
    }
    // 阻塞已经解除：同一入口下次再被挡住时要重新记录，不能被上一次的去重吞掉。
    lastTopShelfHandoffLog = nil
    _ = acceptTopShelfRoute(route)
  }

  /// 交接推进每帧都会执行，重复的同一状态不重复记日志。
  private func logTopShelfHandoff(_ routeID: UUID, _ message: String) {
    if let last = lastTopShelfHandoffLog, last.routeID == routeID, last.message == message { return }
    lastTopShelfHandoffLog = (routeID, message)
    Logger.debug("[TopShelf] 交接：\(message)")
  }

  /// 贵弹窗正在呈现、且还有挂起未入栈的入口：这种交接必须放弃，
  /// 不能等弹窗关闭后才跳（用户编辑完订阅再被带走是新的惊吓）。
  var isTopShelfHandoffBlockedByCostlyModal: Bool {
    CostlyModalPresentation.isPresenting && needsTopShelfResume
  }

  /// 放弃挂起的交接。取消不需要等弹窗关闭，只有入栈才需要等转场结束。
  /// 返回 true 表示这次调用真的放弃了（呈现轮询据此结束本帧）。
  @discardableResult
  func abandonTopShelfHandoffForCostlyModal() -> Bool {
    guard isTopShelfHandoffBlockedByCostlyModal else { return false }
    dropTopShelfOpening(.costlyModal)
    return true
  }

  func endTopShelfPresentation(id: UUID? = nil) {
    if let id, topShelfRoute?.id != id { return }
    topShelfOpeningWatchdog?.cancel()
    topShelfOpeningWatchdog = nil
    deferredRehandoffRoute = nil
    topShelfRoute = nil
    isOpeningTopShelf = false
    lastTopShelfHandoffLog = nil
  }

  /// 「直播」页和账号权限无关，没有直播源时也在，除非在设置里关掉。
  var visibleTabs: [Tab] {
    var tabs = Self.visibleTabs(for: currentUser, backendVersion: apiService.backendVersion)
    if apiService.accountData.bool(for: .showsLiveTVPage) { tabs.insert(.liveTV, at: 1) }
    return tabs
  }

  static func visibleTabs(for token: Token?, backendVersion: BackendVersion = .unknown) -> [Tab] {
    let access = AccessPolicy(user: token, version: backendVersion)
    var tabs: [Tab] = []
    if access.canSearch { tabs.append(.search) }
    if access.canShowLibraryTab { tabs.append(.home) }
    if access.canViewSubscriptions { tabs.append(.subscriptions) }
    if access.canRecommend { tabs.append(.recommend) }
    if access.canExplore { tabs.append(.explore) }
    if access.canViewStatus { tabs.append(.status) }
    tabs.append(.system)
    return tabs
  }

  static func resolvedSelectedTab(_ selectedTab: Tab, visibleTabs: [Tab]) -> Tab {
    if visibleTabs.contains(selectedTab) { return selectedTab }
    let fallbackOrder: [Tab] = [.home, .recommend, .explore, .subscriptions, .status, .search, .system]
    return fallbackOrder.first(where: visibleTabs.contains) ?? .system
  }

  func prepareStartupIfNeeded() async {
    guard !didPrepareStartup else { return }
    didPrepareStartup = true

    if apiService.isLoggedIn {
      let request = startupRequest
      // 有持久化会话时先占住启动门，避免旧权限状态先构造主界面。
      isRefreshingStartupSession = true
      isPreparingStartupSession = true
      await apiService.refreshCurrentUserForStartup()
      guard startupRequest == request else { return }
      sessionManager.finishAccountRestoration()
      rootWillChange.send()
      isPreparingStartupSession = false
      isRefreshingStartupSession = false
      isLoggedIn = apiService.isLoggedIn
      if let route = topShelfRoute, disposition(for: route) == .discard {
        cancelTopShelfOpening()
        dropTopShelfOpening(denialReason)
      }
      // 启动校验期间只能 `.wait` 的入口，现在可以入栈了。
      advanceTopShelfHandoff()
    } else {
      isPreparingStartupSession = false
    }

    if isLoggedIn {
      await loadGlobalSettings(using: apiService, checkBackendVersion: true)
    }
  }

  private func scheduleSettingsRefresh(checkBackendVersion: Bool) {
    let client = apiService
    let credential = client.session.credentialID
    Task { [weak self] in
      guard client.session.credentialID == credential else { return }
      await self?.loadGlobalSettings(using: client, checkBackendVersion: checkBackendVersion)
    }
  }

  private func loadGlobalSettings(using apiService: APIService, checkBackendVersion: Bool) async {
    guard apiService.isValid, apiService.isLoggedIn else { return }
    let checkKey = backendVersionCheckKey(for: apiService.session)
    if checkBackendVersion, backendVersionCheckKey != checkKey,
      backendVersionWarningBaseURL != checkKey.baseURL
    {
      clearBackendVersionWarning()
    }

    do {
      let settings = try await apiService.fetchSettings(reusingStartup: checkBackendVersion)
      guard apiService.isValid, currentBackendVersionCheckKey() == checkKey else { return }
      // 试看可用时在后台补齐默认过滤规则，试看本身不等它。
      apiService.sessionScope.episodeTrial.setUpFilterRulesIfAvailable()
      // 每次刷新重新评估精确版本；同一服务器、同一后端版本的已确认提示由持久化记录去重。
      presentBackendVersionWarning(
        Self.backendVersionWarning(for: settings.BACKEND_VERSION, registry: compatibilityRegistry),
        baseURL: checkKey.baseURL
      )
      if checkBackendVersion {
        backendVersionCheckKey = checkKey
      }
    } catch {
      // 读取失败不弹窗：网络抖动不能变成“版本无法确认”的提示。也不记成已检查，下次刷新会重新评估。
      return
    }
  }

  private func resetBackendVersionCheck() {
    backendVersionCheckKey = nil
    clearBackendVersionWarning()
  }

  private func presentBackendVersionWarning(_ warning: BackendVersionWarning?, baseURL: String) {
    guard let warning,
      backendVersionAcknowledgements()[baseURL]?.contains(warning.id) != true
    else {
      clearBackendVersionWarning()
      return
    }
    let presentation = BackendVersionWarningPresentation(warning: warning, baseURL: baseURL)
    if let displayed = backendVersionWarning,
      displayed != warning || backendVersionWarningBaseURL != baseURL
    {
      pendingBackendVersionWarning = presentation
      return
    }
    if pendingBackendVersionWarning != nil, backendVersionWarning == nil {
      pendingBackendVersionWarning = presentation
      return
    }
    pendingBackendVersionWarning = nil
    backendVersionWarningBaseURL = baseURL
    backendVersionWarning = warning
  }

  private func clearBackendVersionWarning() {
    clearPresentedBackendVersionWarning()
    pendingBackendVersionWarning = nil
  }

  private func backendVersionAcknowledgements() -> [String: [String]] {
    let stored =
      warningDefaults.dictionary(forKey: Self.backendVersionAcknowledgementsKey)
      as? [String: [String]] ?? [:]
    let migrated = stored.mapValues { ids in
      Array(
        Set(
          ids.map { id in
            let parts = id.split(separator: "|", omittingEmptySubsequences: false)
            // 旧格式为 后端版本|最低版本，只有合法的旧最低版本后缀才按迁移处理。
            let version =
              parts.count == 2 && MoviePilotVersion(String(parts[1])) != nil
              ? String(parts[0]) : id
            return MoviePilotVersion(version)?.description ?? version
          })
      ).sorted()
    }
    if migrated != stored {
      warningDefaults.set(migrated, forKey: Self.backendVersionAcknowledgementsKey)
    }
    return migrated
  }

  private func updateAccountPermissionWarning(
    for token: Token?,
    profileIdentity: String? = nil
  ) {
    guard let token else {
      lastAccountPermissionWarningKey = nil
      accountPermissionWarning = nil
      return
    }
    let profileIdentity = profileIdentity
      ?? Self.accountProfileIdentity(
        for: token,
        baseURL: apiService.baseURL,
        profileKey: apiService.profileKey
      )
    guard
      let warning = AccountPermissionWarning.warning(
        for: token,
        profileIdentity: profileIdentity
      )
    else {
      lastAccountPermissionWarningKey = nil
      accountPermissionWarning = nil
      // 权限恢复完整后忘掉上次的确认，以后再被撤销时重新提示。
      let accountData = apiService.accountData
      if accountData.data(for: .acknowledgedPermissionWarning) != nil {
        accountData.setData(nil, for: .acknowledgedPermissionWarning, policy: .maintenance)
      }
      return
    }

    let warningKey = AccountPermissionWarningKey(
      profileIdentity: profileIdentity,
      missingPermissions: warning.missingPermissions
    )
    guard warningKey != lastAccountPermissionWarningKey else { return }
    lastAccountPermissionWarningKey = warningKey
    let acknowledged = apiService.accountData.decoded([String].self, for: .acknowledgedPermissionWarning)
    accountPermissionWarning = acknowledged == warning.missingPermissions.map(\.rawValue) ? nil : warning
  }

  /// 按账号记住用户已知道缺少哪些权限。切换账号或重启后，缺少的权限没变就不再提示。
  func acknowledgeAccountPermissionWarning(_ warning: AccountPermissionWarning) {
    guard accountPermissionWarning == warning else { return }
    apiService.accountData.save(
      warning.missingPermissions.map(\.rawValue), for: .acknowledgedPermissionWarning)
    accountPermissionWarning = nil
  }

  private static func accountProfileIdentity(
    for token: Token,
    baseURL: String,
    profileKey: String?
  ) -> String {
    profileKey ?? "pending:\(baseURL)|name:\(token.user_name)"
  }

  private func currentBackendVersionCheckKey() -> BackendVersionCheckKey {
    backendVersionCheckKey(for: apiService.session)
  }

  private func backendVersionCheckKey(
    for session: APIServiceSessionState
  ) -> BackendVersionCheckKey {
    BackendVersionCheckKey(
      baseURL: session.baseURL,
      token: session.token,
      appVersion: appVersion
    )
  }

  static func backendVersionWarning(
    for backendVersion: String?,
    registry: BackendCompatibilityRegistry = .current
  ) -> BackendVersionWarning? {
    BackendVersionWarning(
      backendVersion: backendVersion,
      registry: registry
    )
  }
}

struct BackendVersionWarningPresentation: Equatable {
  let warning: BackendVersionWarning
  let baseURL: String?
}

private struct BackendVersionCheckKey: Equatable {
  let baseURL: String
  let token: String?
  let appVersion: String
}

struct AccountPermissionWarning: Identifiable, Equatable {
  let id: String
  let title: String
  let message: String
  let missingPermissions: [UserPermissionKey]

  var guideMessage: String {
    let names = missingPermissions.map(\.displayName).joined(separator: "、")
    return "当前账号缺少\(names)权限，需要时请联系 MoviePilot 管理员。"
  }

  static func warning(
    for token: Token,
    profileIdentity: String? = nil
  ) -> AccountPermissionWarning? {
    let missingPermissions = token.missingRecommendedContentPermissions
    guard !missingPermissions.isEmpty else { return nil }
    let missingText = missingPermissions.map(\.displayName).joined(separator: "、")
    let warningIdentity = profileIdentity
      ?? token.user_id.map { "user:\($0)" }
      ?? "name:\(token.user_name)"
    return AccountPermissionWarning(
      id:
        "account-permission-\(warningIdentity)-\(missingPermissions.map(\.rawValue).joined(separator: "-"))",
      title: "账号权限不足",
      message: "当前账号缺少\(missingText)权限，部分入口会隐藏。如有需要，请联系 MoviePilot 管理员开通。",
      missingPermissions: missingPermissions
    )
  }
}

private struct AccountPermissionWarningKey: Equatable {
  let profileIdentity: String
  let missingPermissions: [UserPermissionKey]
}

private extension UserPermissionKey {
  var displayName: String {
    switch self {
    case .discovery:
      return "探索与媒体详情"
    case .search:
      return "资源与字幕搜索"
    case .subscribe:
      return "订阅"
    case .library:
      return "媒体库与播放"
    case .manage:
      return "管理"
    }
  }
}
