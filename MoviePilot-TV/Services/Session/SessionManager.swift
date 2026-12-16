import Combine
import Foundation

/// 冻结到的会话代际：只用来判断这次发起时的实例是否仍然有效。
struct APIServiceSessionSnapshot: Equatable {
  let epoch: UInt64
}

/// 一次会话的公开状态：服务器、凭据、用户、代际和图片分区命名。
struct APIServiceSessionState: Equatable {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let epoch: UInt64
  let imageNamespace: String

  var profileKey: String? {
    guard let userId = currentUser?.user_id else { return nil }
    return "\(baseURL)|user:\(userId)"
  }

  var uiIdentity: String {
    guard token != nil else { return "logged-out" }
    guard let profileKey else { return "pending:\(baseURL)" }
    return "\(profileKey)|\(permissionFingerprint)"
  }

  private var permissionFingerprint: String {
    currentUser?.userPermissions.fingerprint ?? ""
  }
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

/// 会话的唯一持有者和写入方。
///
/// - 会话记录、标记、登录草稿由 `SessionStore` 落盘，`SessionManager` 决定写什么、什么时候写；
///   其他对象只把结果交给它，不自己写盘。
/// - 登录、登出、凭据失效回到登录页和当前会话的发布都在这里完成；`APIService` 只保留同名薄入口。
/// - 确认关系和识别反向缓存按服务器隔离、跨账号复用，因此也不随单个会话实例拆除。
@MainActor
final class SessionManager: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 全局唯一的管理器，绑定全局唯一的 `APIService` 实例。
  static var shared: SessionManager { APIService.appInstance.sessionManager }

  let store: SessionStore
  /// 当前会话实例。实例本身持有本管理器；这里不反向强持有，避免引用环。
  private weak var service: APIService?

  /// 当前会话状态。订阅者收到新值的那一刻，`session` 本身仍是旧值（与 `@Published` 的 willSet 语义一致）。
  @Published private(set) var session: APIServiceSessionState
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

  init(store: SessionStore = SessionStore()) {
    self.store = store
    let initial = store.loadInitialSession()
    session = initial.state
    loginDraft = initial.loginDraft
    storedUsername = initial.username
    storedPassword = initial.password
    recordFormatVersion = initial.formatVersion
    storageLocation = initial.storage
    plaintextConsents = store.plaintextConsents
  }

  func attachService(_ service: APIService) {
    self.service = service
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

  var current: APIService {
    guard let service else {
      preconditionFailure("SessionManager 还没有绑定会话实例")
    }
    return service
  }

  // MARK: - 登录与登出

  func login(
    username: String,
    password: String,
    serverURL: String? = nil,
    fromLoginPage: Bool = false
  ) async throws -> Token {
    let result = try await current.performLoginRequest(
      username: username,
      password: password,
      serverURL: serverURL,
      fromLoginPage: fromLoginPage
    )
    replaceSession(
      baseURL: result.baseURL,
      token: result.token.access_token,
      currentUser: result.token,
      username: username,
      password: password,
      persist: true,
      verifiedPermissions: true,
      cookies: result.cookies
    )
    return result.token
  }

  func reloginStoredSession() async throws -> Token {
    guard let storedUsername, let storedPassword,
      !storedUsername.isEmpty, !storedPassword.isEmpty
    else {
      throw APIError.credentialsUnavailable
    }
    let startingEpoch = session.epoch
    do {
      return try await login(
        username: storedUsername,
        password: storedPassword,
        serverURL: session.baseURL
      )
    } catch APIError.credentialsRejected {
      guard session.epoch == startingEpoch else { throw CancellationError() }
      requireReauthentication(reason: .credentialsRejected)
      throw APIError.credentialsRejected
    } catch APIError.mfaUnsupported {
      guard session.epoch == startingEpoch else { throw CancellationError() }
      requireReauthentication(reason: .mfaUnsupported)
      throw APIError.mfaUnsupported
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

  /// 唯一的会话切换入口：计算新状态、按需落盘、交给实例换 transport，然后在原位置发布新状态。
  ///
  /// 发布点必须留在传输切换之后、拆除旧实例和清理缓存之前：界面靠这次发布整棵换栈，
  /// 发布过早会拿到旧 transport 里的作用域，发布过晚会先看到新缓存命名空间。
  func replaceSession(
    baseURL rawBaseURL: String,
    token: String?,
    currentUser: Token?,
    username: String?,
    password: String?,
    persist: Bool,
    verifiedPermissions: Bool = false,
    cookies: [HTTPCookie] = []
  ) {
    let service = current
    service.resetAuthenticationRecoveryState()
    let normalizedURL = SessionStore.normalizedBaseURL(rawBaseURL) ?? session.baseURL
    let nextEpoch = session.epoch &+ 1
    let provisional = APIServiceSessionState(
      baseURL: normalizedURL,
      token: token,
      currentUser: currentUser,
      epoch: nextEpoch,
      imageNamespace: session.imageNamespace
    )
    let preserveImageNamespace = provisional.profileKey != nil
      && provisional.uiIdentity == session.uiIdentity
    let nextState = APIServiceSessionState(
      baseURL: normalizedURL,
      token: token,
      currentUser: currentUser,
      epoch: nextEpoch,
      imageNamespace: preserveImageNamespace ? session.imageNamespace : UUID().uuidString
    )

    // 同账号续期保留“不保存”的选择。退出、回到登录页或切换账号后重新询问。
    if nextState.profileKey != session.profileKey {
      declinedForCurrentLogin = false
    }
    if verifiedPermissions {
      recordFormatVersion = StoredSessionRecord.featurePermissionsVersion
    } else if token == nil || token != session.token || normalizedURL != session.baseURL {
      recordFormatVersion = nil
    }
    if persist, token?.isEmpty == false {
      persistSession(nextState, username: username, password: password)
    } else {
      pendingPlaintextConsent = nil
    }

    service.installSessionTransition(to: nextState, cookies: cookies) {
      self.session = nextState
      self.storedUsername = username
      self.storedPassword = password
      self.store.saveServerURL(normalizedURL)
    }
  }

  /// 探测或启动校验拿到最新用户、但记录还没升到功能权限格式时，只补齐记录版本，不换会话。
  func markFeaturePermissionsVerified() {
    guard recordFormatVersion == nil else { return }
    recordFormatVersion = StoredSessionRecord.featurePermissionsVersion
    persistSession(session, username: storedUsername, password: storedPassword)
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
      imageNamespace: state.imageNamespace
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
    max(store.loadMarker()?.revision ?? 0, session.epoch) &+ 1
  }
}
