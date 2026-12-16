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
  /// 上一次成功落盘的位置，供设置页显示凭据的实际存储方式。
  private(set) var storageLocation: StoredSessionMarker.Storage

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
  }

  /// 会话实例初始化完成后绑定回来。初始化期间的落盘都通过 `SessionStore`，这里补齐启动时的一次性记录。
  func attachService(_ service: APIService) {
    self.service = service
    bootstrapStoredMarkerIfNeeded()
    if session.token != nil {
      loginDraft = nil
      store.clearLoginDraft()
    }
  }

  var current: APIService {
    guard let service else {
      preconditionFailure("SessionManager 还没有绑定会话实例")
    }
    return service
  }

  var isSessionStoredInKeychain: Bool? {
    guard session.token != nil else { return nil }
    return storageLocation == .keychain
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
    let revision = nextStoredRevision()
    store.saveMarker(StoredSessionMarker(revision: revision, storage: .tombstone))
    storageLocation = .tombstone
    loginDraft = nil
    store.clearLoginDraft()
    store.clearRecordAndLegacyCredentials()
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
    loginDraft = draft
    _ = store.saveLoginDraft(draft)

    let revision = nextStoredRevision()
    store.saveMarker(StoredSessionMarker(revision: revision, storage: .tombstone))
    storageLocation = .tombstone
    store.clearRecordAndLegacyCredentials()
    replaceSession(
      baseURL: draft.serverURL,
      token: nil,
      currentUser: nil,
      username: draft.username,
      password: draft.password,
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
    loginDraft = draft
    _ = store.saveLoginDraft(draft)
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

    if verifiedPermissions {
      recordFormatVersion = StoredSessionRecord.featurePermissionsVersion
    } else if token == nil || token != session.token || normalizedURL != session.baseURL {
      recordFormatVersion = nil
    }
    if persist {
      persistSession(nextState, username: username, password: password)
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

  private func persistSession(
    _ state: APIServiceSessionState,
    username: String?,
    password: String?
  ) {
    guard let token = state.token, !token.isEmpty else { return }
    let revision = nextStoredRevision()
    // 先让旧记录失效；若随后写入或进程中断，重启时宁可退出，也不能复活旧账号。
    store.saveMarker(StoredSessionMarker(revision: revision, storage: .tombstone))
    storageLocation = .tombstone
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
    storageLocation = store.saveRecord(record)
    loginDraft = nil
    store.clearLoginDraft()
  }

  private func nextStoredRevision() -> UInt64 {
    max(store.loadMarker()?.revision ?? 0, session.epoch) &+ 1
  }

  /// 首次以新格式落盘时补上标记；已有标记时不碰磁盘。
  private func bootstrapStoredMarkerIfNeeded() {
    guard !store.hasMarker else { return }
    guard let token = session.token, !token.isEmpty else {
      store.saveMarker(StoredSessionMarker(revision: 1, storage: .tombstone))
      storageLocation = .tombstone
      return
    }
    storageLocation = store.saveRecord(
      StoredSessionRecord(
        formatVersion: recordFormatVersion,
        revision: 1,
        baseURL: session.baseURL,
        token: token,
        currentUser: session.currentUser?.withoutPersistedAccessToken(),
        username: storedUsername,
        password: storedPassword,
        imageNamespace: session.imageNamespace
      )
    )
  }
}
