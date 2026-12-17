import Combine
import Foundation

/// 页面和业务操作按实例判断归属。同账号换票保留快照，A → B → A 也不能让最早的快照重新有效。
nonisolated struct APIServiceSessionSnapshot: Equatable, Hashable {
  let instanceID: UUID
}

struct APIServiceSessionState: Equatable {
  let baseURL: String
  let token: String?
  let currentUser: Token?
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

enum SessionRefreshResult: Equatable {
  case alreadyRefreshed
  case noStoredSession
  case skippedWithoutCredentials
  case refreshed
  case refreshFailed
}

/// 复用会话规范化后的服务器地址和账号键。两种范围分开编码，管理员同意不依赖用户名。
enum PlaintextConsentScope: Codable, Hashable {
  case account(String)
  case server(String)
}

struct PlaintextConsentRequest: Identifiable, Equatable {
  let id = UUID()
  let profileKey: String
  let scope: PlaintextConsentScope

  var isServerWide: Bool {
    if case .server = scope { return true }
    return false
  }
}

enum PlaintextPermission {
  case none
  case account
  case server
  case inherited

  var canRevoke: Bool { self == .account || self == .server }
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

  private let shelfStore: TopShelfSharedStore?
  let store: SessionStore
  private let configuration: URLSessionConfiguration
  private let mediaStores: ServerMediaStores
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
        install()
        changes.send(session)
        if resumeAccountWork { current.resumeAccountWork() }
      }
    }
  }

  private(set) var candidate: UUID?
  /// 并发续期和等待换票的写入共享同一任务。手动登录会取消它，旧操作不能跟随新登录。
  private(set) var renewal: Task<Token, Error>?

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
  @Published private var plaintextConsents: Set<PlaintextConsentScope>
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
    shelfStore: TopShelfSharedStore? = nil,
    mediaStores: ServerMediaStores = ServerMediaStores()
  ) {
    self.mediaStores = mediaStores
    self.store = store
    self.shelfStore = shelfStore
    configuration = sessionConfiguration.copy() as! URLSessionConfiguration
    let initial = store.loadInitialSession()
    current = serviceType.init(
      state: initial.state, sessionConfiguration: configuration, cookies: [], mediaStores: mediaStores)
    loginDraft = initial.loginDraft
    storedUsername = initial.username
    storedPassword = initial.password
    recordFormatVersion = initial.formatVersion
    storageLocation = initial.storage
    plaintextConsents = store.plaintextConsents
    current.sessionManager = self
    if session.token != nil {
      if storageLocation == .userDefaults {
        // 旧版独立字段和明文记录都重新尝试钥匙串，并按当前同意范围处理失败。
        persistSession(session, username: storedUsername, password: storedPassword)
      } else {
        store.clearLoginDraft()
      }
    } else if !store.hasMarker {
      store.invalidateRecord(revision: nextStoredRevision())
    }
  }

  // MARK: - 登录与登出

  /// 等待网络期间，用户可能重新登录或退出。只有仍持有本次尝试编号和原凭据的请求才能提交。
  func login(
    username: String,
    password: String,
    serverURL: String? = nil,
    fromLoginPage: Bool = false,
    renewing: Bool = false
  ) async throws -> Token {
    if renewing {
      if let renewal { return try await renewal.value }
      let credential = session.credentialID
      let task = Task {
        guard session.credentialID == credential else { throw CancellationError() }
        return try await performLogin(username: username, password: password, serverURL: serverURL,
          fromLoginPage: fromLoginPage, renewing: true)
      }
      renewal = task
      defer { if renewal == task { renewal = nil } }
      return try await task.value
    }
    renewal?.cancel()
    renewal = nil
    return try await performLogin(username: username, password: password, serverURL: serverURL,
      fromLoginPage: fromLoginPage, renewing: false)
  }

  private func performLogin(
    username: String, password: String, serverURL: String?, fromLoginPage: Bool, renewing: Bool
  ) async throws -> Token {
    try Task.checkCancellation()
    let origin = current
    let credential = origin.session.credentialID
    let attempt = UUID()
    candidate = attempt
    defer {
      if candidate == attempt {
        candidate = nil
        if current === origin && origin.needsVerification { origin.resumeAccountWork() }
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
      throw error
    }
    try Task.checkCancellation()
    guard candidate == attempt, current === origin, session.credentialID == credential else {
      throw CancellationError()
    }
    candidate = nil
    replaceSession(
      baseURL: result.baseURL, token: result.token.access_token, currentUser: result.token,
      username: username, password: password, persist: true, verifiedPermissions: true,
      cookies: result.cookies, source: renewing ? .renewal : .login, check: result.check)
    return result.token
  }

  func reloginStoredSession() async throws -> Token {
    guard let storedUsername, let storedPassword,
      !storedUsername.isEmpty, !storedPassword.isEmpty else { throw APIError.credentialsUnavailable }
    let credential = session.credentialID
    do {
      return try await login(
        username: storedUsername, password: storedPassword, serverURL: session.baseURL, renewing: true)
    } catch APIError.credentialsRejected {
      guard session.credentialID == credential else { throw CancellationError() }
      requireReauthentication(reason: .credentialsRejected)
      throw APIError.credentialsRejected
    } catch APIError.mfaUnsupported {
      guard session.credentialID == credential else { throw CancellationError() }
      requireReauthentication(reason: .mfaUnsupported)
      throw APIError.mfaUnsupported
    }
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
    renewal?.cancel()
    renewal = nil
    clearStoredSession()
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
    renewal?.cancel()
    renewal = nil
    let draft = LoginDraft(
      serverURL: session.baseURL,
      username: storedUsername ?? session.currentUser?.user_name ?? "",
      password: storedPassword,
      reason: reason
    )
    clearStoredSession()
    loginDraft = store.saveLoginDraft(draft)
    replaceSession(
      baseURL: draft.serverURL,
      token: nil,
      currentUser: nil,
      username: draft.username,
      password: loginDraft?.password,
      persist: false
    )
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
    replaceSession(
      baseURL: session.baseURL, token: session.token, currentUser: user ?? session.currentUser,
      username: storedUsername, password: storedPassword, persist: true,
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
  func replaceSession(
    baseURL rawBaseURL: String, token: String?, currentUser: Token?,
    username: String?, password: String?, persist: Bool,
    verifiedPermissions: Bool = false, cookies: [HTTPCookie] = [],
    source: SessionUpdate = .login, check: AccountCheck? = nil
  ) {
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
    // 首次核实功能权限时仍要升级旧登录记录。归属已核实也可能有上次未写完的本地迁移。
    let unchangedProbe = probe && session.backendVersion == version
      && currentUser == session.currentUser && transition.ownership == session.ownership
      && (!verifiedPermissions || recordFormatVersion != nil)
    if unchangedProbe && (!session.canMaintainAccount || session.pendingTrialMigration == nil) {
      previous.applyCheck(check)
      return
    }
    let reuse = transition.reusesInstance
    var next = APIServiceSessionState(
      baseURL: normalizedURL, token: token, currentUser: currentUser,
      imageNamespace: reuse ? session.imageNamespace : UUID().uuidString,
      ownership: transition.ownership, backendVersion: version, instanceID: reuse ? session.instanceID : UUID(),
      credentialID: reuse && probe ? session.credentialID : UUID(),
      upgradingShelfFrom: reuse ? session.upgradingShelfFrom : nil)
    if !reuse { candidate = nil }
    // “本次不保存”跟随这次登录。同账号自动续期、首次核实归属或权限改变都不能重新询问。
    if !transition.continuesLogin {
      declinedForCurrentLogin = false
      pendingPlaintextConsent = nil
    }
    if verifiedPermissions {
      recordFormatVersion = StoredSessionRecord.featurePermissionsVersion
    } else if !probe {
      recordFormatVersion = nil
    }

    if next.canMaintainAccount, let account = next.account {
      next.ownership.bindTrialMigration(to: account)
      let freshFallback = account.owner == .unsupported
        && !EpisodeTrialStorage.hasData(for: account, defaults: store.defaults)
      if let source = next.pendingTrialMigration {
        if source.hasPrefix("episodeTrial.v2."), probe { next.upgradingShelfFrom = session.imageNamespace }
        if EpisodeTrialStorage.migrate(from: source, to: account, defaults: store.defaults) {
          next.ownership.trialMigration = nil
        } else if unchangedProbe {
          // 日志仍留给原分区。再次写入失败时无需重复持久化和通知整个会话。
          previous.applyCheck(check)
          return
        }
      }
      // 不把退出或重登前遗留的整个分区转交给后来拿到同一编号的人。
      if freshFallback, next.pendingTrialMigration == nil {
        next.ownership.migrationSource = account.trialKey
      }
    }
    if persist, token != nil {
      persistSession(next, username: username, password: password)
    }
    storedUsername = username
    storedPassword = password
    store.saveServerURL(normalizedURL)
    publishSession(resumeAccountWork: true) {
      if reuse {
        previous.install(next, cookies: cookies, check: check, probe: probe)
      } else {
        previous.invalidate()
        let service = APIService(
          state: next, sessionConfiguration: configuration, cookies: cookies, mediaStores: mediaStores)
        service.sessionManager = self
        service.applyCheck(check)
        current = service
      }
    }
  }

  /// 供移除账号时按归属清理本机数据。试看回滚失败时不撤销绑定，下一次核对可继续恢复。
  func clearAccountData(_ account: AccountIdentity) throws {
    var state = session
    let affected = try EpisodeTrialStorage.clear(account, ownership: &state.ownership, defaults: store.defaults)
    let reloadTrial = state.account.map { affected.contains($0.trialKey) } == true
    if state.ownership != session.ownership {
      persistSession(state, username: storedUsername, password: storedPassword)
      publishSession {
        current.install(state, cookies: current.sessionCookies, check: nil, probe: true)
        if reloadTrial { current.resetTrial() }
      }
    } else if reloadTrial {
      current.resetTrial()
    }
    try shelfStore?.clearAccount(account.shelfKey)
  }

  // MARK: - 本机凭据保存

  var plaintextPermission: PlaintextPermission {
    plaintextPermission(for: session)
  }

  private func plaintextPermission(for state: APIServiceSessionState) -> PlaintextPermission {
    guard state.token != nil else { return .none }
    if plaintextConsents.contains(.server(state.baseURL)) {
      return state.currentUser?.canRequestSuperUserEndpoints == true ? .server : .inherited
    }
    if let key = state.profileKey, plaintextConsents.contains(.account(key)) {
      return .account
    }
    return .none
  }

  func respondToPlaintextConsent(_ request: PlaintextConsentRequest, allow: Bool) {
    guard request == pendingPlaintextConsent else { return }
    pendingPlaintextConsent = nil
    guard allow else {
      declinedForCurrentLogin = true
      return
    }
    plaintextConsents.insert(request.scope)
    store.plaintextConsents = plaintextConsents
    // 弹窗期间同账号可能已换票。只保存此刻的内存记录，不在弹窗里持有密码或令牌。
    persistSession(session, username: storedUsername, password: storedPassword)
  }

  func revokePlaintextConsent(for snapshot: APIServiceSessionSnapshot) {
    guard current.isSessionUnchanged(from: snapshot), plaintextPermission.canRevoke else { return }

    if storageLocation == .userDefaults {
      declinedForCurrentLogin = true
      clearStoredSession()
      saveUnsavedSessionPrefill(session, username: storedUsername)
    }
    if let key = session.profileKey {
      plaintextConsents.remove(.account(key))
    }
    if session.currentUser?.canRequestSuperUserEndpoints == true {
      plaintextConsents.remove(.server(session.baseURL))
    }
    store.plaintextConsents = plaintextConsents
  }

  private func persistSession(
    _ state: APIServiceSessionState,
    username: String?,
    password: String?
  ) {
    guard let token = state.token, !token.isEmpty else { return }
    // 已经选择本次不保存时，后台换票也不能重新开启自动登录。退出后主动登录仍先试钥匙串。
    if storageLocation == .tombstone, declinedForCurrentLogin {
      saveUnsavedSessionPrefill(state, username: username)
      return
    }
    let revision = nextStoredRevision()
    store.invalidateRecord(revision: revision)
    let record = StoredSessionRecord(
      formatVersion: recordFormatVersion,
      revision: revision,
      baseURL: state.baseURL,
      token: token,
      currentUser: state.currentUser?.withoutPersistedAccessToken(),
      username: username,
      password: password,
      imageNamespace: state.imageNamespace,
      ownership: state.ownership,
      lastConfirmedBackendVersion: state.backendVersion.readable?.description
    )
    loginDraft = nil
    if store.saveRecordInKeychain(record) {
      storageLocation = .keychain
    } else {
      store.deleteKeychainRecord()
      if plaintextPermission(for: state) != .none, store.savePlaintextRecord(record) {
        storageLocation = .userDefaults
      } else {
        storageLocation = .tombstone
        saveUnsavedSessionPrefill(state, username: username)
        requestPlaintextConsentIfNeeded(for: state)
        return
      }
    }
    pendingPlaintextConsent = nil
    store.clearLoginDraft()
  }

  private func requestPlaintextConsentIfNeeded(for state: APIServiceSessionState) {
    // 只有 token 的旧记录先留在内存，等 /user/current 补齐身份后再问。
    guard let key = state.profileKey, let user = state.currentUser,
      let id = user.user_id, id > 0, !declinedForCurrentLogin,
      plaintextPermission(for: state) == .none
    else {
      pendingPlaintextConsent = nil
      return
    }
    let scope: PlaintextConsentScope = user.canRequestSuperUserEndpoints
      ? .server(state.baseURL) : .account(key)
    if pendingPlaintextConsent?.profileKey != key || pendingPlaintextConsent?.scope != scope {
      pendingPlaintextConsent = PlaintextConsentRequest(profileKey: key, scope: scope)
    }
  }

  private func saveUnsavedSessionPrefill(_ state: APIServiceSessionState, username: String?) {
    store.saveLoginDraft(LoginDraft(
      serverURL: state.baseURL,
      username: username ?? state.currentUser?.user_name ?? "",
      password: nil,
      reason: .sessionNotSaved
    ))
  }

  private func clearStoredSession() {
    store.invalidateRecord(revision: nextStoredRevision())
    store.deleteKeychainRecord()
    storageLocation = .tombstone
    pendingPlaintextConsent = nil
  }

  private func nextStoredRevision() -> UInt64 {
    (store.loadMarker()?.revision ?? 0) &+ 1
  }
}
