import Combine
import Foundation
import TVServices

/// 页面和业务操作按实例判断归属。同账号换票保留快照，A → B → A 也不能让最早的快照重新有效。
nonisolated struct APIServiceSessionSnapshot: Equatable, Hashable {
  let instanceID: UUID
}

struct APIServiceSessionState: Equatable {
  let baseURL: String
  let token: String?
  var currentUser: Token?
  let imageNamespace: String
  var ownership = AccountOwnership()
  var backendVersion: BackendVersion = .unknown
  /// 页面、导航栈和共享作用域的身份。
  var instanceID = UUID()
  /// 同一实例换票后，旧凭据的认证结论和 Cookie 只属于原请求。
  var credentialID = UUID()
  var upgradingShelfFrom: String?

  static func profile(baseURL: String, user: Token?) -> String? {
    guard let id = user?.user_id, id > 0 else { return nil }
    return "\(baseURL)|user:\(id)"
  }

  var profileKey: String? { Self.profile(baseURL: baseURL, user: currentUser) }
  var account: AccountIdentity? {
    guard let profileKey, let owner = ownership.lastConfirmed else { return nil }
    return AccountIdentity(profileKey: profileKey, owner: owner)
  }

  var canMaintainAccount: Bool { token != nil && account != nil && !ownership.pending }

  var pendingTrialMigration: String? { ownership.trialMigration?.source }
}

struct PlaintextConsentRequest: Identifiable, Equatable {
  let id = UUID()
  let recordID: UUID
  let instanceID: UUID
  let loginID: UUID
}

enum PlaintextPermission {
  case none
  case account

  var canRevoke: Bool { self == .account }
}

/// 同一管理器创建的客户端共享这两份按服务器分区的缓存。详情预载收尾时可能只剩客户端，
/// 它要能继续访问原来的缓存，不能再通过弱引用去找管理器。
struct ServerMediaStores {
  #if TESTING
    /// 测试默认只存内存。验证重启恢复时，读写两端各用独立的缓存实例指向同一文件。
    let mappings: MediaMappingStore
    let rejections = MediaRecognitionRejectionStore(fileURL: nil)

    init(mappingFileURL: URL? = nil) {
      mappings = MediaMappingStore(fileURL: mappingFileURL)
    }
  #else
    let mappings = MediaMappingStore()
    let rejections = MediaRecognitionRejectionStore()
  #endif
}

/// 统一提交登录、换票和登出。由这里决定何时保存会话、版本标记与登录草稿，`SessionStore` 负责落盘。
/// 管理器强持有当前客户端。切换账号先使旧客户端失效，仍持有它的任务无法借用新账号的凭据。
@MainActor
final class SessionManager: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let store: SessionStore
  let accountData: AccountDataStore
  private let configuration: URLSessionConfiguration
  private let mediaStores: ServerMediaStores
  private let notifyShelfChange: () -> Void
  @Published private(set) var current: APIService
  var session: APIServiceSessionState { current.session }
  private let changes = PassthroughSubject<APIServiceSessionState, Never>()
  /// 订阅时先给当前状态。后续通知在新传输和客户端都安装完后发出，回调里可以立即取用 `current`。
  /// 只观察 `$current` 会漏掉同一实例内的换票和归属补核。
  var sessions: AnyPublisher<APIServiceSessionState, Never> {
    changes.prepend(session).eraseToAnyPublisher()
  }

  /// 发布会话时观察者会同步创建新任务。它们属于新会话，不能继承触发重登的那次写入。
  private func publishSession(resumeAccountWork: Bool = false, _ install: () -> Void) {
    SessionOperation.$verifiedMutation.withValue(nil) {
      SessionOperation.$isBackground.withValue(false) {
        SessionOperation.$hasForegroundOwner.withValue(nil) {
          install()
          accountData.searchSuggestions.activate(current.accountData.searchAccount?.key)
          changes.send(session)
          if resumeAccountWork { current.resumeAccountWork() }
        }
      }
    }
  }

  var focusEmphasisEnabled: Bool {
    if current.accountData.hasPreferenceAccount {
      return current.accountData.focusEmphasisEnabled
    }
    guard session.token == nil else { return FocusEmphasis.defaultEnabled }
    return accountData.focusEmphasis(forLastUsed: store.index.account(store.index.lastUsedID))
  }

  private(set) var candidate: UUID?

  /// 先订阅当前实例，再在消费队列核对发送者，过滤已排队的旧通知。
  func notifications(_ name: Notification.Name, onMainQueue: Bool = false) -> AnyPublisher<Notification, Never> {
    let events = $current.map { service in
      NotificationCenter.default.publisher(for: name, object: service)
    }.switchToLatest().eraseToAnyPublisher()
    let delivered = onMainQueue ? events.receive(on: DispatchQueue.main).eraseToAnyPublisher() : events
    return delivered.filter { [weak self] in
      guard let self else { return false }
      return ($0.object as? APIService) === self.current && self.current.isValid
    }.eraseToAnyPublisher()
  }

  /// 凭据被拒、缺少凭据时留给登录页预填的草稿。只在本机有效。
  var loginDraft: LoginDraft?
  private(set) var storedUsername: String?
  private(set) var storedPassword: String?
  /// 记录里的功能权限格式版本；只有登录或 `/user/current` 成功后才升级。
  private(set) var recordFormatVersion: Int?
  @Published private(set) var storageLocation: StoredSessionMarker.Storage
  @Published private(set) var pendingPlaintextConsent: PlaintextConsentRequest?
  @Published private(set) var plaintextPermission: PlaintextPermission = .none
  private(set) var recordID: UUID?
  var indexedAccountID: UUID? { store.index.account(recordID)?.id }
  private(set) var loginID = UUID()
  private var upgradingLogin = false
  private let retainsAccounts: Bool
  static let selectAtLaunchKey = "accounts.selectAtLaunch"
  let accountUpdates = PassthroughSubject<Void, Never>()
  enum AccountOperationFailure { case switching, removal, logout, expiredCredentials }
  let accountOperationFailed = PassthroughSubject<AccountOperationFailure, Never>()
  let receivedAvatar = PassthroughSubject<String?, Never>()
  private(set) var awaitsLaunchSelection = false
  private(set) var acceptsLaunchLink = false
  private(set) var signInTarget: UUID?
  private(set) var restoringAccountID: UUID?
  private(set) var restorationRequest: UUID?
  private(set) var manualSwitch = false
  private(set) var unreadableAccounts = Set<UUID>()

  private var declinedForCurrentLogin = false

  #if TESTING
    func configureFixture(
      baseURL: String, token: String?, currentUser: Token?, username: String?, password: String?,
      cookies: [HTTPCookie]
    ) {
      var next = APIServiceSessionState(
        baseURL: SessionStore.normalizedBaseURL(baseURL) ?? session.baseURL,
        token: token, currentUser: currentUser, imageNamespace: UUID().uuidString,
        ownership: AccountOwnership(lastConfirmed: .unsupported, pending: false))
      if next.profileKey != nil && next.profileKey == session.profileKey,
        next.currentUser?.userPermissions.fingerprint == session.currentUser?.userPermissions.fingerprint {
        next = APIServiceSessionState(
          baseURL: next.baseURL, token: token, currentUser: currentUser, imageNamespace: session.imageNamespace,
          ownership: next.ownership, backendVersion: session.backendVersion, instanceID: session.instanceID)
      }
      candidate = nil
      storedUsername = username
      storedPassword = password
      publishSession { current.configureFixture(next, cookies: cookies) }
    }
  #endif

  init(
    store: SessionStore = SessionStore(),
    sessionConfiguration: URLSessionConfiguration = .ephemeral,
    serviceType: APIService.Type = APIService.self,
    shelfStore: @escaping () throws -> TopShelfSharedStore? = { nil },
    notifyShelfChange: @escaping () -> Void = { TVTopShelfContentProvider.topShelfContentDidChange() },
    searchSuggestionURL: URL? = nil,
    mediaStores: ServerMediaStores = ServerMediaStores(),
    retainsAccounts: Bool = false
  ) {
    self.retainsAccounts = retainsAccounts
    self.mediaStores = mediaStores
    self.notifyShelfChange = notifyShelfChange
    self.store = store
    self.accountData = AccountDataStore(
      defaults: store.defaults, shelfStore: shelfStore, searchSuggestionURL: searchSuggestionURL)
    configuration = sessionConfiguration.copy() as! URLSessionConfiguration
    let waits = retainsAccounts && store.index.accounts.count > 1
      && store.defaults.bool(forKey: Self.selectAtLaunchKey)
    awaitsLaunchSelection = waits
    acceptsLaunchLink = waits
    let initial = store.loadInitialSession(waitForSelection: waits)
    accountData.migrateGlobalPreferences(to: initial.state.profileKey)
    current = serviceType.init(
      state: initial.state, sessionConfiguration: configuration, cookies: [], mediaStores: mediaStores,
      accountData: accountData)
    loginDraft = initial.loginDraft
    storedUsername = initial.username
    storedPassword = initial.password
    recordFormatVersion = initial.formatVersion
    storageLocation = initial.storage
    current.sessionManager = self
    if session.token != nil {
      resumeCredentials(initial)
      if retainsAccounts { restoringAccountID = indexedAccountID }
    } else if retainsAccounts, !waits, store.hasIndex {
      if let failed = store.index.account(store.index.restoreID) {
        unreadableAccounts.insert(failed.id)
        signInTarget = failed.id
      } else if store.index.accounts.count == 1, let only = store.index.accounts.first,
        store.savedStorage(for: only.id) == nil {
        // 移除上次使用的人以后，仍有凭据的账号留给用户手动选择。
        signInTarget = only.id
      }
    } else if !store.hasIndex && !store.hasMarker {
      store.invalidateRecord(revision: 1, id: nil)
    }
  }

  private func resumeCredentials(_ initial: InitialSession) {
    recordID = initial.recordID
    loginID = initial.loginID ?? UUID()
    upgradingLogin = initial.recordID == nil
    if initial.legacyPersonalConsent || session.profileKey.map({ store.consent(for: $0).permits(loginID) }) == true {
      plaintextPermission = .account
    } else if upgradingLogin && initial.storage == .userDefaults {
      // 旧明文没有本人的许可。即使新记录校验失败或索引写入中断，也只保留本次内存登录。
      store.invalidateRecord(revision: store.nextRevision(for: nil), id: nil)
      storageLocation = .tombstone
    }
    if initial.storage == .userDefaults || (upgradingLogin && session.profileKey != nil) {
      persistSession(session, username: storedUsername, password: storedPassword,
        legacyConsent: initial.legacyPersonalConsent)
    } else {
      store.clearLoginDraft()
    }
  }

  // MARK: - 登录与登出

  /// 等待网络期间，用户可能重新登录或退出。只有仍持有本次尝试编号和原凭据的请求才能提交。
  func login(
    username: String,
    password: String,
    serverURL: String? = nil,
    fromLoginPage: Bool = false, target: StoredAccount? = nil
  ) async throws -> Token {
    current.authRecovery.cancelRenewal()
    return try await performLogin(username: username, password: password, serverURL: serverURL,
      fromLoginPage: fromLoginPage, renewing: false, attempt: UUID(), target: target)
  }

  #if TESTING
    func reloginStoredSession() async throws -> Token {
      try await current.authRecovery.renew()
    }
  #endif

  func renew(from service: APIService, attempt: UUID) async throws -> Token {
    guard current === service, candidate == nil else { throw CancellationError() }
    guard let storedUsername, let storedPassword,
      !storedUsername.isEmpty, !storedPassword.isEmpty else { throw APIError.credentialsUnavailable }
    return try await performLogin(username: storedUsername, password: storedPassword, serverURL: session.baseURL,
      fromLoginPage: false, renewing: true, attempt: attempt)
  }

  /// 仅旧令牌尚无编号时允许补齐身份。自动恢复不得把原密码交给另一个账号。
  private func verifiedLoginName(for user: Token?, baseURL: String) throws -> String? {
    guard let user else { return storedUsername }
    if let expected = session.profileKey,
      APIServiceSessionState.profile(baseURL: baseURL, user: user) != expected {
      requireReauthentication(reason: .credentialsRejected)
      throw APIError.credentialsRejected
    }
    // 辅助认证的登录名可能与用户资料不同。只跟随原来一致的用户名改名。
    if let oldName = session.currentUser?.user_name, storedUsername == oldName, !user.user_name.isEmpty {
      return user.user_name
    }
    return storedUsername
  }

  private func performLogin(
    username: String, password: String, serverURL: String?, fromLoginPage: Bool, renewing: Bool, attempt: UUID,
    target: StoredAccount? = nil
  ) async throws -> Token {
    try Task.checkCancellation()
    let origin = current
    let credential = origin.session.credentialID
    candidate = attempt
    defer {
      if candidate == attempt {
        candidate = nil
        if current === origin { origin.authRecovery.schedule() }
      }
    }
    let result: APIServiceLoginResult
    do {
      result = try await origin.performLoginRequest(
        username: username, password: password, serverURL: serverURL, fromLoginPage: fromLoginPage,
        attempt: attempt)
    } catch {
      guard candidate == attempt, current === origin, session.credentialID == credential,
        !Task.isCancelled else { throw CancellationError() }
      // 拒绝也只在候选仍有效的提交点生效，等待者不能用迟到的失败清除另一次登录。
      if renewing {
        switch error {
        case APIError.credentialsRejected: requireReauthentication(reason: .credentialsRejected)
        case APIError.mfaUnsupported: requireReauthentication(reason: .mfaUnsupported)
        default: break
        }
      }
      throw error
    }
    try Task.checkCancellation()
    guard candidate == attempt, current === origin, session.credentialID == credential else {
      throw CancellationError()
    }
    let profile = APIServiceSessionState.profile(baseURL: result.baseURL, user: result.token)
    if let target {
      try reloginTarget(id: target.id, login: target.loginID, owner: target.lastOwner)
      guard profile == target.profileKey else {
        throw APIError.serverMessage("登录返回了其他账号，请改用“添加账号”。")
      }
    }
    if !renewing, retainsAccounts, profile == nil {
      throw APIError.serverMessage("未取得用户编号，请检查服务器后重试。")
    }
    let loginName = renewing ? try verifiedLoginName(for: result.token, baseURL: result.baseURL) : username
    candidate = nil
    guard replaceSession(
      baseURL: result.baseURL, token: result.token.access_token, currentUser: result.token,
      username: loginName, password: password, persist: true, verifiedPermissions: true,
      cookies: result.cookies, source: renewing ? .renewal : .login, check: result.check)
    else { throw APIError.serverMessage("无法保存账号列表，请稍后重试。") }
    return result.token
  }

  func rejectCredential(from service: APIService) {
    guard service === current, session.ownership.credentialRejected != true else { return }
    var state = session
    state.ownership.pending = true
    state.ownership.credentialRejected = true
    state.backendVersion = state.backendVersion.pending
    // 撤销原凭据的认领资格，已经绑定目标账号的迁入保留到下次核实。
    state.ownership.migrationSource = nil
    publishSession {
      current.markCredentialRejected(state)
      persistSession(state, username: storedUsername, password: storedPassword)
    }
  }

  func logout() {
    guard endLogin(reason: .signedOut) else {
      accountOperationFailed.send(.logout)
      return
    }
    // 退出只清理这次登录已打开的分区。凭据被拒后重新登录可能没有稳定账号编号。
    if let account = current.accountData.searchAccount {
      accountData.clearSearchRecords(for: account, onLogout: true)
    }
    signInTarget = retainsAccounts && store.index.accounts.count == 1 ? indexedAccountID : nil
    loginDraft = nil
    store.clearLoginDraft()
    replaceSession(
      baseURL: session.baseURL,
      token: nil,
      currentUser: nil,
      username: nil,
      password: nil,
      persist: false
    )
    NotificationCenter.default.post(name: .sessionDidLogout, object: nil)
  }

  /// 凭据被拒或缺少凭据：清掉记录、把可预填的信息留给登录页，当前会话切到未登录。
  func requireReauthentication(reason: LoginDraftReason) {
    let draft = LoginDraft(
      serverURL: session.baseURL,
      username: storedUsername ?? session.currentUser?.user_name ?? "",
      password: storedPassword,
      reason: reason
    )
    signInTarget = retainsAccounts ? indexedAccountID : nil
    let retired = endLogin(reason: reason == .mfaUnsupported ? .mfaUnsupported : .expired)
    if signInTarget != nil {
      store.clearLoginDraft()
      loginDraft = nil
    } else {
      loginDraft = store.saveLoginDraft(draft)
    }
    replaceSession(
      baseURL: draft.serverURL,
      token: nil,
      currentUser: nil,
      username: draft.username,
      password: loginDraft?.password,
      persist: false
    )
    if !retired { accountOperationFailed.send(.expiredCredentials) }
  }

  func updateLoginDraft(
    serverURL: String,
    username: String,
    password: String,
    reason: LoginDraftReason? = nil
  ) {
    guard let resolvedReason = reason ?? loginDraft?.reason else { return }
    let draft = LoginDraft(
      serverURL: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
      username: username,
      password: password,
      reason: resolvedReason
    )
    loginDraft = store.saveLoginDraft(draft)
  }

  // MARK: - 会话切换

  /// 探测只合并资料与归属，不能把探测时读到的旧 token 或 Cookie 写回。
  /// 请求返回时手动登录可能已经开始，迟到的用户资料不能抢先提交，打断这次登录。
  func acceptProbe(
    from service: APIService, credential: UUID, user: Token?,
    check: AccountCheck? = nil
  ) throws {
    guard current === service, session.credentialID == credential, candidate == nil,
      session.ownership.credentialRejected != true else {
      throw CancellationError()
    }
    if let user, user.access_token != session.token { throw CancellationError() }
    let loginName = try verifiedLoginName(for: user, baseURL: session.baseURL)
    replaceSession(
      baseURL: session.baseURL, token: session.token, currentUser: user ?? session.currentUser,
      username: loginName, password: storedPassword, persist: true,
      verifiedPermissions: user != nil, cookies: service.sessionCookies, source: .probe, check: check)
  }

  /// 独立的基础设置刷新不证明用户或归属有效。只把核实过的版本写回同一份登录记录。
  func acceptBaseSettings(
    _ basic: GlobalSettings?, from service: APIService, credential: UUID, failure: VerificationFailure? = nil
  ) throws {
    guard current === service, session.credentialID == credential, candidate == nil,
      session.ownership.credentialRejected != true else { throw CancellationError() }
    let previous = session.backendVersion
    var state = session
    state.backendVersion = basic.map { BackendVersion($0.BACKEND_VERSION) }
      ?? (failure == nil ? previous.pending : previous.afterRefreshFailure)
    let minimum = OwnerEvidence.minimumBackendVersion
    if state.canMaintainAccount, state.backendVersion.confirmed != nil {
      if case .verified = state.ownership.lastConfirmed, !state.backendVersion.confirmedSupports(minimum) {
        // 低版本已足以确认不支持归属，按正常核对流程关闭原分区。
        try acceptProbe(from: service, credential: credential, user: nil,
          check: AccountCheck(owner: .unavailable, settings: basic))
        return
      }
      if state.ownership.lastConfirmed == .unsupported,
        !previous.supportsReading(minimum), state.backendVersion.confirmedSupports(minimum) {
        // 从旧版或未知版本恢复时，旧的“不支持”无法证明当前接口仍不可用。
        state.ownership.pending = true
      }
    }
    let recheckingOwner = state.ownership != session.ownership
    if state.token != nil, recheckingOwner || state.backendVersion.readable != previous.readable {
      persistSession(state, username: storedUsername, password: storedPassword)
    }
    if recheckingOwner {
      publishSession { service.installBaseSettings(basic, state: state, failure: failure) }
    } else {
      service.installBaseSettings(basic, state: state, failure: failure)
      if previous != state.backendVersion { accountUpdates.send() }
    }
  }

  enum SessionUpdate { case login, renewal, probe }

  /// 本次登录的保存选择按服务器和用户编号延续。账号分区还要核实 owner，
  /// 复用页面和缓存则还要核对有效权限。只有原凭据的首次核实可以原地打开分区。
  private struct SessionTransition {
    let ownership: AccountOwnership
    let continuesLogin: Bool
    let reusesInstance: Bool

    init(
      from old: APIServiceSessionState, baseURL: String, user: Token?,
      source: SessionUpdate, check: AccountCheck?
    ) {
      let profile = APIServiceSessionState.profile(baseURL: baseURL, user: user)
      let sameProfile = profile != nil && profile == old.profileKey
      let authenticated = check?.authenticated == true
      let owner = check?.owner.resolve(version: check?.settings?.BACKEND_VERSION, authenticated: authenticated)
      let malformed = check?.owner == .malformed && owner == nil
      var next = AccountOwnership()
      if source == .probe && sameProfile {
        next = old.ownership
      } else if source == .renewal && sameProfile {
        // 换票只延续已绑定的迁移，不能继承原凭据的认领资格。
        next.lastConfirmed = old.ownership.lastConfirmed
        next.trialMigration = old.ownership.trialMigration
      }
      if let owner, authenticated {
        next.lastConfirmed = owner
        next.pending = false
      } else if malformed || (owner != nil && owner != next.lastConfirmed) {
        next.pending = true
        next.lastConfirmed = nil
      }
      // 无新结论时沿用以上初值。原凭据保留核实状态，新凭据和冷启动仍须核对。
      ownership = next
      let sameAccount = sameProfile && old.account != nil && next.lastConfirmed == old.ownership.lastConfirmed
      if case .verified(let before) = old.ownership.lastConfirmed, case .verified(let after) = next.lastConfirmed,
        before != after {
        continuesLogin = false
      } else {
        continuesLogin = source != .login && sameProfile
      }
      let unopened = source == .probe && old.account == nil && old.ownership.pending
      reusesInstance = continuesLogin && (sameAccount || unopened)
        && user?.userPermissions.fingerprint == old.currentUser?.userPermissions.fingerprint
    }
  }

  /// 所有会话变化在这里提交。先确定实例和账号分区，再保存新状态，最后统一通知观察者。
  /// 同实例换票时，观察者拿到新凭据就可能立即发请求，因此通知前必须先装好凭据和对应协议。
  @discardableResult
  func replaceSession(
    baseURL rawBaseURL: String, token: String?, currentUser: Token?,
    username: String?, password: String?, persist: Bool,
    verifiedPermissions: Bool = false, cookies: [HTTPCookie] = [],
    source: SessionUpdate = .login, check: AccountCheck? = nil
  ) -> Bool {
    let previous = current
    let normalizedURL = SessionStore.normalizedBaseURL(rawBaseURL) ?? session.baseURL
    let transition = SessionTransition(
      from: session, baseURL: normalizedURL, user: currentUser, source: source, check: check)
    if case .denied(let status) = check?.owner, !transition.ownership.pending,
      transition.ownership.lastConfirmed == .unsupported {
      Logger.warning("[Session] 账号归属接口返回 \(status)，按服务器和用户编号区分账号")
    }
    let probe = source == .probe
    // 有基础设置就以本轮结果为准。同一实例只探测用户时保留版本，换票或读取失败时改为待核实。
    // 新实例没有本轮设置时不能继承旧实例的版本。
    let version: BackendVersion
    if let basic = check?.settings {
      version = BackendVersion(basic.BACKEND_VERSION)
    } else if transition.reusesInstance {
      if probe && check?.publishesSettings != true {
        version = session.backendVersion
      } else if probe && check?.versionFailure != nil {
        version = session.backendVersion.afterRefreshFailure
      } else {
        version = session.backendVersion.pending
      }
    } else {
      version = .unknown
    }
    let reuse = transition.reusesInstance
    var next = APIServiceSessionState(
      baseURL: normalizedURL, token: token, currentUser: currentUser,
      imageNamespace: reuse ? session.imageNamespace : UUID().uuidString,
      ownership: transition.ownership, backendVersion: version, instanceID: reuse ? session.instanceID : UUID(),
      credentialID: reuse && probe ? session.credentialID : UUID(),
      upgradingShelfFrom: reuse ? session.upgradingShelfFrom : nil)
    let nextLoginID = transition.continuesLogin ? loginID : UUID()
    if source == .login {
      if let token {
        let deferredShelf = awaitsLaunchSelection ? store.index.account(store.index.restoreID) : nil
        if persist, retainsAccounts, let profile = next.profileKey {
          // 先确认新登录能进入列表，再替换凭据和当前实例。中断时新 loginID 不会读到上一份密码。
          let id = store.index.account(profile: profile)?.id ?? UUID()
          let record = makeRecord(next, token: token, username: username, password: password,
            id: id, login: nextLoginID, format: StoredSessionRecord.featurePermissionsVersion)
          guard store.registerLogin(record) else { return false }
        }
        signInTarget = nil
        if let deferredShelf { withdrawShelf(for: deferredShelf) }
      }
      awaitsLaunchSelection = false
      acceptsLaunchLink = false
      restoringAccountID = nil
      manualSwitch = false
    }
    defer {
      if verifiedPermissions, let currentUser, session.profileKey != nil {
        receivedAvatar.send(currentUser.avatar)
      }
    }
    // 首次核实功能权限或索引尚未接管时仍须写入，归属已核实也可能有未完成的本地迁移。
    let unchangedProbe = probe && session.backendVersion == version
      && currentUser?.withoutPersistedAccessToken() == session.currentUser?.withoutPersistedAccessToken()
      && transition.ownership == session.ownership
      && (!verifiedPermissions || recordFormatVersion != nil)
      && (!retainsAccounts || next.profileKey == nil || indexedAccountID != nil)
    if unchangedProbe {
      previous.updateAvatar(currentUser?.avatar)
      if !accountData.hasResumableTrialMigration(for: session) {
        previous.applyCheck(check)
        return true
      }
    }
    if !reuse { candidate = nil }
    // “本次不保存”跟随这次登录。同账号自动续期、首次核实归属或权限改变都不能重新询问。
    if !transition.continuesLogin {
      loginID = nextLoginID
      recordID = next.profileKey.flatMap { store.index.account(profile: $0)?.id }
      upgradingLogin = probe && upgradingLogin && session.profileKey == nil
      declinedForCurrentLogin = false
      plaintextPermission = .none
      pendingPlaintextConsent = nil
    } else if source == .renewal && (session.account == nil || next.account == nil) {
      // 无法按同一归属换票时，新凭据不能继承尚未核实的保存许可。
      loginID = UUID()
      plaintextPermission = .none
      pendingPlaintextConsent = nil
    } else if !reuse {
      pendingPlaintextConsent = nil
    }
    if verifiedPermissions {
      recordFormatVersion = StoredSessionRecord.featurePermissionsVersion
    } else if !probe {
      recordFormatVersion = nil
    }

    if next.canMaintainAccount, let account = next.account {
      let preparation = accountData.prepareTrialPartition(for: account, ownership: &next.ownership)
      if preparation.upgradedFromLegacy, probe {
        next.upgradingShelfFrom = session.imageNamespace
      }
      if !preparation.migrationCompleted, unchangedProbe {
        // 日志仍留给原分区。再次写入失败时无需重复持久化和通知整个会话。
        previous.applyCheck(check)
        return true
      }
    }
    if persist, token != nil {
      if next.profileKey != session.profileKey || source == .login {
        accountData.migrateGlobalPreferences(to: next.profileKey)
      }
      persistSession(next, username: username, password: password)
    }
    if let recordID { unreadableAccounts.remove(recordID) }
    storedUsername = username
    storedPassword = password
    store.saveServerURL(normalizedURL)
    publishSession(resumeAccountWork: true) {
      if reuse {
        previous.install(next, cookies: cookies, check: check, probe: probe)
      } else {
        previous.invalidate()
        let service = APIService(
          state: next, sessionConfiguration: configuration, cookies: cookies, mediaStores: mediaStores,
          accountData: accountData)
        service.sessionManager = self
        service.applyCheck(check)
        current = service
        if probe, let failure = check?.authenticationFailure {
          service.authRecovery.resumeAfterIsolation(failure)
        }
      }
    }
    return true
  }

  /// 主屏共享区实际启用本实例后，才替换上一次的清理依据。
  @discardableResult
  func didActivateShelf(for state: APIServiceSessionState) -> Bool {
    guard state.instanceID == session.instanceID, let account = state.account else { return false }
    guard let recordID else { return !retainsAccounts }
    var index = store.index
    guard let i = index.accounts.firstIndex(where: { $0.id == recordID }),
      index.accounts[i].loginID == loginID, index.accounts[i].cleanupIdentity == account else { return false }
    if index.accounts[i].imageNamespace == state.imageNamespace { return true }
    index.accounts[i].imageNamespace = state.imageNamespace
    guard store.saveIndex(index) else {
      Logger.warning("[Session] 无法更新主屏清理依据")
      return false
    }
    return true
  }

  /// 移除账号使用确认过的目标行。未核实过归属时只清偏好，不猜测搜索和试看的分区。
  func clearAccountData(for row: StoredAccount) async throws {
    try await clearAccountData(profileKey: row.profileKey, owner: row.lastOwner, row: row)
  }

  /// 清理指定的已知分区，包括同一编号下尚未完成迁出的旧分区。
  func clearAccountData(_ account: AccountIdentity) async throws {
    try await clearAccountData(
      profileKey: account.profileKey, owner: account.owner, row: store.index.account(profile: account.profileKey))
  }

  private func clearAccountData(profileKey: String, owner: AccountOwner?, row: StoredAccount?) async throws {
    guard accountData.clearPreferences(for: profileKey, row: row) else { throw CocoaError(.fileWriteUnknown) }
    guard let owner else { return }
    let account = AccountIdentity(profileKey: profileKey, owner: owner)
    var state = session
    let currentProfile = state.profileKey == profileKey
    var cleanup = currentProfile ? state.ownership : AccountOwnership()
    if cleanup.trialMigration == nil, row?.cleanupIdentity == account,
      let binding = row?.trialMigration, binding.destination == account.trialKey {
      cleanup.trialMigration = binding
    }
    try await accountData.clearOwnedData(account, ownership: cleanup) { ownership, affectsAccount in
      if let row, row.cleanupIdentity == account, row.trialMigration != nil {
        var index = store.index
        if let i = index.accounts.firstIndex(of: row) {
          index.accounts[i].trialMigration = nil
          if !store.saveIndex(index) { Logger.warning("[Session] 未能清除试看迁移绑定") }
        }
      }
      guard currentProfile else { return }
      state.ownership = ownership
      let reloadTrial = affectsAccount(state.account)
      if state.ownership != session.ownership {
        persistSession(state, username: storedUsername, password: storedPassword)
        publishSession {
          current.install(state, cookies: current.sessionCookies, check: nil, probe: true)
          if reloadTrial { current.resetTrial() }
        }
      } else if reloadTrial {
        current.resetTrial()
      }
    }
  }

  // MARK: - 本机凭据保存

  func respondToPlaintextConsent(_ request: PlaintextConsentRequest, allow: Bool) {
    guard request == pendingPlaintextConsent, request.recordID == recordID,
      request.instanceID == session.instanceID, request.loginID == loginID else { return }
    pendingPlaintextConsent = nil
    defer { accountUpdates.send() }
    guard allow else {
      declinedForCurrentLogin = true
      return
    }
    plaintextPermission = .account
    persistSession(session, username: storedUsername, password: storedPassword)
  }

  @discardableResult
  func revokePlaintextConsent(for snapshot: APIServiceSessionSnapshot) -> Bool {
    guard current.isSessionUnchanged(from: snapshot), plaintextPermission.canRevoke,
      let profile = session.profileKey, let recordID else { return true }
    guard store.revokeConsent(for: profile) else { return false }
    defer { accountUpdates.send() }
    plaintextPermission = .none
    if storageLocation == .userDefaults {
      if upgradingLogin {
        store.retireLegacySession()
        upgradingLogin = false
      }
      declinedForCurrentLogin = true
      store.invalidateRecord(revision: store.nextRevision(for: recordID), id: recordID)
      storageLocation = .tombstone
      saveUnsavedSessionPrefill(session, username: storedUsername)
      var next = store.index
      guard let i = next.accounts.firstIndex(where: { $0.id == recordID }) else { return true }
      if next.restoreID == recordID { next.restoreID = nil }
      next.accounts[i].reason = .notSaved
      if !store.saveIndex(next) {
        Logger.warning("[Session] 明文已撤回，账号索引未能更新")
      }
    }
    return true
  }

  /// 本人明确同意可随同次登录延续。重新登录时，只有核实了相同归属才能沿用。
  private func reconcileConsent(for state: APIServiceSessionState, profile: String, legacyConsent: Bool) {
    let saved = store.consent(for: profile)
    var next = saved
    if let owner = state.ownership.lastConfirmed, !state.ownership.pending, let previous = saved.confirmed {
      if previous.owner != owner {
        next.confirmed = nil
        if previous.loginID == loginID { plaintextPermission = .none }
      } else if !declinedForCurrentLogin {
        plaintextPermission = .account
      }
    }
    next.temporary = nil
    if plaintextPermission == .account {
      if case .legacy(let id, let owner) = saved.temporary, id == loginID {
        // 首次核实只固定本次许可的边界。后续探测短暂失去归属时，仍须识别换人。
        if let owner, let current = state.account?.owner, current != owner {
          plaintextPermission = .none
        } else {
          next.temporary = .legacy(loginID, owner: owner ?? state.account?.owner)
        }
      } else if legacyConsent && state.account == nil {
        next.temporary = .legacy(loginID, owner: nil)
      } else if let owner = state.ownership.lastConfirmed {
        next.confirmed = .init(owner: owner, loginID: loginID)
      } else if next.confirmed?.loginID != loginID {
        next.temporary = .pending(loginID)
      }
    }
    if next != saved, !store.saveConsent(next, for: profile) {
      plaintextPermission = .none
      Logger.error("[Session] 未能保存个人授权，不写入明文")
    }
  }

  private func makeRecord(
    _ state: APIServiceSessionState, token: String, username: String?, password: String?,
    id: UUID?, login: UUID, format: Int?
  ) -> StoredSessionRecord {
    StoredSessionRecord(
      formatVersion: format, revision: store.nextRevision(for: id), baseURL: state.baseURL, token: token,
      currentUser: state.currentUser?.withoutPersistedAccessToken(),
      username: username, password: password, imageNamespace: state.imageNamespace,
      ownership: state.ownership, lastConfirmedBackendVersion: state.backendVersion.readable?.description,
      recordID: id, loginID: id == nil ? nil : login)
  }

  private func persistSession(
    _ state: APIServiceSessionState, username: String?, password: String?, legacyConsent: Bool = false
  ) {
    guard let token = state.token, !token.isEmpty else { return }
    if let profile = state.profileKey {
      if recordID == nil {
        recordID = store.index.account(profile: profile)?.id ?? (upgradingLogin ? store.migrationTarget(for: profile) : UUID())
      }
      reconcileConsent(for: state, profile: profile, legacyConsent: legacyConsent)
    } else if store.hasIndex {
      var next = store.index
      // 新登录尚无稳定编号，不可写入旧账号的槽位，也不可让重启回到上一个账号。
      if !retainsAccounts {
        for old in next.accounts {
          store.discardRecord(old.id)
          store.endTemporaryConsent(for: old.profileKey)
        }
        next.accounts.removeAll()
        next.lastUsedID = nil
      }
      next.restoreID = nil
      store.saveIndex(next)
      storageLocation = .tombstone
      saveUnsavedSessionPrefill(state, username: username)
      return
    } else if upgradingLogin && storageLocation == .keychain && state.ownership.credentialRejected != true {
      // 只有版本更新时保留原钥匙串记录。凭据已被明确拒绝时必须把拒绝结论一并写入。
      return
    }

    let record = makeRecord(state, token: token, username: username, password: password,
      id: recordID, login: loginID, format: recordFormatVersion)
    var storage = store.writeCredentials(record, allowPlaintext: plaintextPermission == .account,
      declined: declinedForCurrentLogin)
    var keychainUnavailable = storage == .tombstone
    if recordID != nil {
      let result = store.commitAccount(record, storage: storage, upgrading: upgradingLogin, retainsAccounts: retainsAccounts)
      if result == .saved {
        upgradingLogin = false
      } else {
        if upgradingLogin, storageLocation != .tombstone {
          // 仅允许仍有效的来源留到下次启动重试。
          guard state.ownership.credentialRejected == true else { return }
          store.retireLegacySession()
          upgradingLogin = false
        }
        // 索引写入失败时，改存明文也不能解决索引故障。
        if result == .unreadable { keychainUnavailable = true }
        storage = .tombstone
      }
    }
    storageLocation = storage
    loginDraft = nil
    if storage == .tombstone {
      saveUnsavedSessionPrefill(state, username: username)
      guard keychainUnavailable else {
        pendingPlaintextConsent = nil
        return
      }
      if let recordID, !declinedForCurrentLogin, plaintextPermission == .none,
        pendingPlaintextConsent == nil {
        pendingPlaintextConsent = PlaintextConsentRequest(
          recordID: recordID, instanceID: state.instanceID, loginID: loginID)
      }
    } else {
      pendingPlaintextConsent = nil
      store.clearLoginDraft()
    }
  }

  private func saveUnsavedSessionPrefill(_ state: APIServiceSessionState, username: String?) {
    if retainsAccounts && indexedAccountID != nil {
      store.clearLoginDraft()
      return
    }
    store.saveLoginDraft(LoginDraft(
      serverURL: state.baseURL,
      username: username ?? state.currentUser?.user_name ?? "",
      password: nil,
      reason: .sessionNotSaved
    ))
  }

  /// 主动退出必须确认重启后不能恢复。服务端拒绝的会话即使清理失败也要立即停用。
  private func endLogin(reason: StoredAccount.SignInReason) -> Bool {
    var retired = true
    // 先清除未接管的来源，不能让后续写入空索引掩盖这次迁移。
    if !store.hasIndex {
      retired = store.retireLegacySession()
    } else if let recordID {
      var next = store.index
      let invalidated = store.discardRecord(recordID, keepingMarker: retainsAccounts)
      if let i = next.accounts.firstIndex(where: { $0.id == recordID }) {
        if retainsAccounts {
          next.accounts[i].reason = reason
        } else {
          next.accounts.remove(at: i)
          next.lastUsedID = nil
        }
      }
      next.restoreID = nil
      let indexed = store.saveIndex(next)
      retired = indexed || invalidated
      if !indexed, retired || reason != .signedOut { unreadableAccounts.insert(recordID) }
    }
    if !retired {
      Logger.error("[Session] 无法确认本机登录记录已失效")
      if reason == .signedOut { return false }
    }
    if let profile = session.profileKey { store.endTemporaryConsent(for: profile) }
    upgradingLogin = false
    storageLocation = .tombstone
    pendingPlaintextConsent = nil
    return retired
  }
}

extension SessionManager {
  func beganChoosingAccount() { acceptsLaunchLink = false }

  func consumeSignInTarget() {
    signInTarget = nil
    accountUpdates.send()
  }

  func finishAccountRestoration() {
    restoringAccountID = nil
    manualSwitch = false
    accountUpdates.send()
  }

  /// 只有尚未操作的冷启动选择页能使用上次账号的卡片，不能根据卡片搜索其他账号。
  func openLaunchAccount(for key: String?) -> Bool {
    guard awaitsLaunchSelection, acceptsLaunchLink, let key,
      let row = store.index.account(store.index.restoreID), row.id == store.index.lastUsedID,
      row.cleanupIdentity?.shelfKey == key else { return false }
    return activateAccount(row.id, fromLaunchCard: true)
  }

  @discardableResult
  func activateAccount(_ id: UUID, fromLaunchCard: Bool = false) -> Bool {
    if id == recordID, session.token != nil { return true }
    guard !Task.isCancelled, !unreadableAccounts.contains(id), let row = store.index.account(id) else { return false }
    if !fromLaunchCard { beganChoosingAccount() }
    // 选回上次登录等同于延迟冷启动恢复。手动选择仍需挡住核对期间迟到的卡片。
    let resumingLastLogin = awaitsLaunchSelection && recordID == nil
      && store.index.restoreID == id && store.index.lastUsedID == id
    guard let initial = store.restoreAccount(id, switching: !resumingLastLogin) else {
      unreadableAccounts.insert(id)
      accountUpdates.send()
      return false
    }
    // 索引可能还保留上一次登录的清理归属。卡片无法交接时，仍可手动进入这份登录。
    if fromLaunchCard, initial.state.account?.shelfKey != row.cleanupIdentity?.shelfKey { return false }
    var next = store.index
    next.restoreID = id
    next.lastUsedID = id
    let old = store.index.account(recordID ?? store.index.restoreID)
    guard store.saveIndex(next) else {
      Logger.error("[Session] 无法更新切换目标")
      accountOperationFailed.send(.switching)
      return false
    }
    if !resumingLastLogin, let old { withdrawShelf(for: old) }
    candidate = nil
    awaitsLaunchSelection = false
    acceptsLaunchLink = false
    manualSwitch = !fromLaunchCard
    restoringAccountID = id
    restorationRequest = initial.state.instanceID
    signInTarget = nil
    unreadableAccounts.remove(id)
    accountData.migrateGlobalPreferences(to: row.profileKey)
    publishSession {
      current.invalidate()
      pendingPlaintextConsent = nil
      declinedForCurrentLogin = false
      plaintextPermission = .none
      loginDraft = nil
      storedUsername = initial.username
      storedPassword = initial.password
      recordFormatVersion = initial.formatVersion
      storageLocation = initial.storage
      let service = APIService(
        state: initial.state, sessionConfiguration: configuration, cookies: [], mediaStores: mediaStores,
        accountData: accountData)
      service.sessionManager = self
      current = service
      resumeCredentials(initial)
      store.saveServerURL(row.baseURL)
    }
    return true
  }

  /// 主屏属于另一账号时无须撤回。共享存储无法访问时保留账号行供重试。
  @discardableResult
  private func withdrawShelf(for row: StoredAccount) -> Bool {
    do {
      if try accountData.withdrawShelf(for: row) { notifyShelfChange() }
      return true
    } catch {
      // 旧快照可能已经移走，只有写入空状态失败。此时重试不会再匹配旧快照。
      notifyShelfChange()
      Logger.error("[TopShelf] 未能撤下原账号的主屏内容")
      return false
    }
  }

  /// 对话框固定的登录未变时，允许首次核对补齐归属，拒绝已经确认的归属发生变化。
  func confirmedRow(id: UUID, login: UUID, owner: AccountOwner?) -> StoredAccount? {
    guard let row = store.index.account(id), row.loginID == login,
      owner == nil || owner == row.lastOwner else { return nil }
    return row
  }

  @discardableResult
  func reloginTarget(id: UUID, login: UUID, owner: AccountOwner?) throws -> StoredAccount {
    guard let row = confirmedRow(id: id, login: login, owner: owner) else {
      throw APIError.serverMessage("账号已更改，请返回重新选择。")
    }
    return row
  }

  @discardableResult
  func removeAccount(_ target: StoredAccount) -> Bool {
    guard let row = confirmedRow(id: target.id, login: target.loginID, owner: target.lastOwner) else { return false }
    let isCurrent = recordID == row.id
    let id = row.id
    beganChoosingAccount()
    guard withdrawShelf(for: row) else {
      accountOperationFailed.send(.removal)
      return false
    }
    guard store.revokeConsent(for: row.profileKey) else {
      Logger.error("[Session] 未能清除个人授权，保留账号")
      accountOperationFailed.send(.removal)
      return false
    }
    store.discardRecord(id)
    if isCurrent {
      candidate = nil
      current.invalidate()
      pendingPlaintextConsent = nil
      storageLocation = .tombstone
    }
    let registered = accountData.beginRemoval(of: row)
    var next = store.index
    if registered {
      next.accounts.removeAll { $0.id == id }
      if next.lastUsedID == id { next.lastUsedID = nil }
    } else if let i = next.accounts.firstIndex(where: { $0.id == id }) {
      next.accounts[i].reason = .signedOut
    }
    if next.restoreID == id { next.restoreID = nil }
    let saved = store.saveIndex(next)
    signInTarget = nil
    if store.index.accounts.isEmpty { awaitsLaunchSelection = false }
    if isCurrent {
      loginDraft = nil
      store.clearLoginDraft()
      replaceSession(baseURL: session.baseURL, token: nil, currentUser: nil,
        username: nil, password: nil, persist: false)
      NotificationCenter.default.post(name: .sessionDidLogout, object: nil)
    } else {
      accountUpdates.send()
    }
    guard registered && saved else {
      Logger.error("[Session] 移除未完成，保留账号行供重试")
      accountOperationFailed.send(.removal)
      return false
    }
    unreadableAccounts.remove(id)
    Task { @MainActor [weak self] in
      guard let self else { return }
      let cleared = accountData.retryTrialDeletions(for: row.profileKey)
      if let active = session.account, cleared.contains(active.trialKey) { current.resetTrial() }
    }
    return true
  }
}
