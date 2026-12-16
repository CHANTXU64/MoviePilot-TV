import Combine
import Foundation

struct APIServiceSessionSnapshot: Equatable, Hashable {
  let instanceID: UUID
}

struct APIServiceSessionState: Equatable {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let imageNamespace: String
  var ownership = AccountOwnership()
  var instanceID = UUID()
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

/// 会话记录的唯一写入方。更换账号时整体替换客户端，不把新账号交给旧任务。
@MainActor
final class SessionManager: ObservableObject {
  nonisolated deinit {}

  static let shared = SessionManager(shelfStore: TopShelfSharedStore.appGroupStore())
  private let shelfStore: TopShelfSharedStore?
  let store: SessionStore
  private let configuration: URLSessionConfiguration
  @Published private(set) var current: APIService
  var session: APIServiceSessionState { current.session }
  private let changes = PassthroughSubject<APIServiceSessionState, Never>()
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
          ownership: next.ownership, instanceID: session.instanceID)
      }
      candidate = nil
      storedUsername = username
      storedPassword = password
      publishSession { current.configureFixture(next, cookies: cookies) }
    }

    var mediaMappingStoreFileURLForTesting: URL?
    var recognitionRejectionStoreFileURLForTesting: URL?
  #endif

  /// 后端确认过的跨来源 → TMDB 关系：按服务器隔离、跨账号复用、存 30 天，不随会话拆除。
  /// 测试实例默认只存内存（不写盘、不留临时文件），同一 baseURL 的用例互不可见；
  /// 要验证落盘的用例用 `mediaMappingStoreFileURLForTesting` 指定文件。
  private lazy var mediaMappingStoreStorage: MediaMappingStore = {
    #if TESTING
      MediaMappingStore(fileURL: mediaMappingStoreFileURLForTesting)
    #else
      return MediaMappingStore()
    #endif
  }()

  var mediaMappingStore: MediaMappingStore { mediaMappingStoreStorage }

  /// 名称识别的反向缓存：跳过去后年份明显对不上的 TMDB 条目，这个来源以后不再用。
  /// 和确认关系一样按服务器隔离、不随会话拆除；测试实例默认只存内存。
  private lazy var recognitionRejectionStoreStorage: MediaRecognitionRejectionStore = {
    #if TESTING
      MediaRecognitionRejectionStore(fileURL: recognitionRejectionStoreFileURLForTesting)
    #else
      return MediaRecognitionRejectionStore()
    #endif
  }()

  var recognitionRejectionStore: MediaRecognitionRejectionStore { recognitionRejectionStoreStorage }

  init(
    store: SessionStore = SessionStore(),
    sessionConfiguration: URLSessionConfiguration = .ephemeral,
    serviceType: APIService.Type = APIService.self,
    shelfStore: TopShelfSharedStore? = nil
  ) {
    self.store = store
    self.shelfStore = shelfStore
    configuration = sessionConfiguration.copy() as! URLSessionConfiguration
    let initial = store.loadInitialSession()
    current = serviceType.init(state: initial.state, sessionConfiguration: configuration, cookies: [])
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

  func login(
    username: String,
    password: String,
    serverURL: String? = nil,
    fromLoginPage: Bool = false,
    renewing: Bool = false
  ) async throws -> Token {
    let origin = current
    let credential = origin.session.credentialID
    let attempt = UUID()
    candidate = attempt
    defer {
      if candidate == attempt {
        candidate = nil
        if current === origin && session.ownership.pending { origin.resumeAccountWork() }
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
    do {
      return try await login(
        username: storedUsername, password: storedPassword, serverURL: session.baseURL, renewing: true)
    } catch APIError.credentialsRejected {
      requireReauthentication(reason: .credentialsRejected)
      throw APIError.credentialsRejected
    } catch APIError.mfaUnsupported {
      requireReauthentication(reason: .mfaUnsupported)
      throw APIError.mfaUnsupported
    }
  }

  func rejectCredential(from service: APIService) {
    guard service === current, session.ownership.credentialRejected != true else { return }
    var state = session
    state.ownership.pending = true
    state.ownership.credentialRejected = true
    state.ownership.migrationSource = nil
    publishSession {
      current.markCredentialRejected(state)
      persistSession(state, username: storedUsername, password: storedPassword)
    }
  }

  func logout() {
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

  /// 探测只合并资料与归属。token 和 Cookie 始终来自发起本轮核对的凭据。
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
      } else if source == .renewal && sameProfile && !malformed {
        // 新凭据只能沿用上次确认的比较基准，不能继承原凭据的迁移资格。
        next.lastConfirmed = old.ownership.lastConfirmed
      }
      if let owner, authenticated {
        next.lastConfirmed = owner
        next.pending = false
      } else if check != nil {
        next.pending = true
        if malformed || (owner != nil && owner != next.lastConfirmed) {
          next.lastConfirmed = nil
        }
      }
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
    if probe, currentUser == session.currentUser, transition.ownership == session.ownership,
      !verifiedPermissions || recordFormatVersion != nil {
      previous.applyCheck(check)
      return
    }
    let reuse = transition.reusesInstance
    var next = APIServiceSessionState(
      baseURL: normalizedURL, token: token, currentUser: currentUser,
      imageNamespace: reuse ? session.imageNamespace : UUID().uuidString,
      ownership: transition.ownership, instanceID: reuse ? session.instanceID : UUID(),
      credentialID: reuse && probe ? session.credentialID : UUID(),
      upgradingShelfFrom: reuse ? session.upgradingShelfFrom : nil)
    if !reuse { candidate = nil }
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
      let source = next.ownership.migrationSource
      let freshFallback = account.owner == .unsupported
        && !EpisodeTrialStorage.hasData(for: account, defaults: store.defaults)
      if let source, source != account.trialKey {
        if source.hasPrefix("episodeTrial.v2."), probe { next.upgradingShelfFrom = session.imageNamespace }
        if EpisodeTrialStorage.migrate(from: source, to: account, defaults: store.defaults) {
          next.ownership.migrationSource = nil
        }
      }
      // 不把退出或重登前遗留的整个分区转交给后来拿到同一编号的人。
      if freshFallback, next.ownership.migrationSource == nil {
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
        let service = APIService(state: next, sessionConfiguration: configuration, cookies: cookies)
        service.sessionManager = self
        service.applyCheck(check)
        current = service
      }
    }
  }

  func clearAccountData(_ account: AccountIdentity) {
    EpisodeTrialStorage.clear(account, defaults: store.defaults)
    if session.account == account { current.resetTrial() }
    if let shelf = shelfStore {
      do { try shelf.clearAccount(account.shelfKey) }
      catch { Logger.warning("[Session] 无法清除该账号的主屏内容") }
    }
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
      ownership: state.ownership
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
