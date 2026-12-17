import Foundation

// MARK: - 落盘格式

/// 落盘的会话记录。`formatVersion` 缺失表示旧客户端只保存了分类，不区分“后端未配置功能开关”。
struct StoredSessionRecord: Codable {
  /// 功能权限开始随记录保存的格式版本。
  static let featurePermissionsVersion = 1

  let formatVersion: Int?
  let revision: UInt64
  let baseURL: String
  let token: String
  let currentUser: Token?
  let username: String?
  let password: String?
  let imageNamespace: String
  var ownership: AccountOwnership?
  /// 待核实时仍保存上次确认的版本号。恢复原账号时只作待核实值，无法确定账号时按未知处理。
  var lastConfirmedBackendVersion: String?

  enum CodingKeys: String, CodingKey {
    case formatVersion, revision, baseURL, token, currentUser, username, password, imageNamespace, ownership, lastConfirmedBackendVersion
  }
}

/// 记录在哪、哪个 revision 才算权威。
///
/// 写入顺序固定：先把标记写成 tombstone，再写记录，最后写回真实位置。
/// 中途退出时重启只会看到 tombstone，宁可回到登录页，也不能复活旧账号。
struct StoredSessionMarker: Codable {
  enum Storage: String, Codable {
    case keychain
    case userDefaults
    case tombstone
  }

  let revision: UInt64
  let storage: Storage
}

/// 启动时从磁盘恢复出的会话。`state` 只说明记录本身，不代表 token 已被服务端验证。
struct InitialSession {
  let state: APIServiceSessionState
  let username: String?
  let password: String?
  let storage: StoredSessionMarker.Storage
  let loginDraft: LoginDraft?
  var formatVersion: Int? = nil
}

/// 当前 token 对应的已保存用户，按来源区分“没有”和“读不出来”。
enum StoredCurrentUserState {
  case missing
  case invalidToken
  case restored(Token)
}

enum LoginDraftReason: String, Codable, Equatable {
  case credentialsRejected
  case mfaUnsupported
  case missingCredentials
  case missingServerURL
  case sessionNotSaved
}

struct LoginDraft: Codable, Equatable {
  let serverURL: String
  let username: String
  let password: String?
  let reason: LoginDraftReason

  var withoutPassword: LoginDraft {
    LoginDraft(serverURL: serverURL, username: username, password: nil, reason: reason)
  }
}

// MARK: - 存取

protocol SessionKeychain {
  func save(_ value: String, service: String, account: String) -> Bool
  func read(service: String, account: String) -> String?
  func delete(service: String, account: String) -> Bool
}

extension KeychainHelper: SessionKeychain {}

/// 会话记录、标记、登录草稿和旧格式迁移的唯一读写入口。
/// 读取只认标记指向的那一份。钥匙串写入失败后的保存方式由 SessionManager 决定。
final class SessionStore {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  private static let keychainService = "MoviePilot-TV"
  private static let accessTokenAccount = "accessToken"
  private static let currentUserAccount = "currentUser"
  private static let sessionRecordAccount = "sessionRecord.v2"
  private static let sessionMarkerKey = "sessionMarker.v2"
  private static let loginDraftAccount = "loginDraft.v1"
  private static let loginDraftMarkerKey = "loginDraftMarker.v1"
  private static let serverURLKey = "serverURL"
  /// 本机还没设置过服务器地址时登录页的默认值。
  static let defaultBaseURL = "http://192.168.1.1:3000"
  /// 新格式标记引入前，各类凭据分别写在独立的钥匙串项里。
  private static let legacyCredentialAccounts = ["accessToken", "currentUser", "username", "password"]

  private static let consentKey = "sessionPlaintextConsent.v1"
  let defaults: UserDefaults
  private let keychain: any SessionKeychain

  init(defaults: UserDefaults = .standard, keychain: any SessionKeychain = KeychainHelper.shared) {
    self.defaults = defaults
    self.keychain = keychain
  }

  var plaintextConsents: Set<PlaintextConsentScope> {
    get {
      guard let data = defaults.data(forKey: Self.consentKey) else { return [] }
      return (try? JSONDecoder().decode(Set<PlaintextConsentScope>.self, from: data)) ?? []
    }
    set {
      defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.consentKey)
    }
  }

  // MARK: 启动恢复

  func loadInitialSession() -> InitialSession {
    let storedBaseURL = Self.normalizedBaseURL(defaults.string(forKey: Self.serverURLKey))
    let fallbackBaseURL = storedBaseURL ?? Self.defaultBaseURL
    let persistedLoginDraft = loadLoginDraft()
    if hasMarker {
      for account in Self.legacyCredentialAccounts { defaults.removeObject(forKey: account) }
    }
    if let marker = loadMarker() {
      let restored = restoreInitialSession(
        from: marker,
        fallbackBaseURL: fallbackBaseURL,
        loginDraft: persistedLoginDraft
      )
      if restored.storage != .userDefaults {
        defaults.removeObject(forKey: Self.sessionRecordAccount)
      }
      return restored
    }

    defaults.removeObject(forKey: Self.sessionRecordAccount)
    // 新格式标记存在但无法解码时必须失败关闭，不能退回旧字段复活已退出的账号。
    if hasMarker {
      return loggedOutInitialSession(baseURL: fallbackBaseURL, loginDraft: persistedLoginDraft)
    }

    return migrateLegacyInitialSession(
      baseURL: storedBaseURL,
      fallbackBaseURL: fallbackBaseURL,
      persistedLoginDraft: persistedLoginDraft
    )
  }

  private func restoreInitialSession(
    from marker: StoredSessionMarker,
    fallbackBaseURL: String,
    loginDraft: LoginDraft?
  ) -> InitialSession {
    guard marker.storage != .tombstone,
      let record = loadRecord(from: marker.storage),
      record.revision == marker.revision,
      let normalizedURL = Self.normalizedBaseURL(record.baseURL),
      !record.token.isEmpty
    else {
      return loggedOutInitialSession(
        baseURL: fallbackBaseURL,
        loginDraft: loginDraft
      )
    }

    let restoredUser = record.currentUser?.withRestoredAccessToken(record.token)
    guard record.currentUser == nil || restoredUser != nil else {
      return loggedOutInitialSession(
        baseURL: fallbackBaseURL,
        loginDraft: loginDraft
      )
    }
    let profile = APIServiceSessionState.profile(baseURL: normalizedURL, user: restoredUser)
    var ownership = record.ownership ?? .upgrade(profile: profile)
    ownership.pending = true
    if case .verified(let owner) = ownership.lastConfirmed, !AccountOwner.isValid(owner) {
      ownership = AccountOwnership()
    } else if ownership.migrationSource != nil, let profile, let owner = ownership.lastConfirmed {
      // 旧记录只保存来源和上次确认的归属。先固定原目标，不能等下一次探测后再推断。
      ownership.bindTrialMigration(to: AccountIdentity(profileKey: profile, owner: owner))
    }
    return InitialSession(
      state: APIServiceSessionState(
        baseURL: normalizedURL,
        token: record.token,
        currentUser: restoredUser,
        imageNamespace: record.imageNamespace,
        ownership: ownership,
        backendVersion: profile == nil ? .unknown : BackendVersion(record.lastConfirmedBackendVersion).pending
      ),
      username: record.username,
      password: record.password,
      storage: marker.storage,
      loginDraft: nil,
      formatVersion: record.formatVersion
    )
  }

  private func migrateLegacyInitialSession(
    baseURL: String?,
    fallbackBaseURL: String,
    persistedLoginDraft: LoginDraft?
  ) -> InitialSession {
    let legacyUsername = keychain.read(
      service: Self.keychainService, account: "username")
      ?? defaults.string(forKey: "username")
    let legacyPassword = keychain.read(
      service: Self.keychainService, account: "password")
      ?? defaults.string(forKey: "password")
    guard let legacyToken = storedAccessToken, !legacyToken.isEmpty else {
      clearStoredSessionCredentials()
      return loggedOutInitialSession(baseURL: fallbackBaseURL, loginDraft: persistedLoginDraft)
    }
    guard let baseURL else {
      let draft = LoginDraft(
        serverURL: "",
        username: legacyUsername ?? "",
        password: legacyPassword,
        reason: .missingServerURL
      )
      let savedDraft = saveLoginDraft(draft)
      clearStoredSessionCredentials()
      return loggedOutInitialSession(baseURL: fallbackBaseURL, loginDraft: savedDraft)
    }

    let legacyUser: Token?
    if case .restored(let user) = storedCurrentUserState(storedToken: legacyToken) {
      legacyUser = user
    } else {
      legacyUser = nil
    }
    return InitialSession(
      state: APIServiceSessionState(
        baseURL: baseURL,
        token: legacyToken,
        currentUser: legacyUser,
        imageNamespace: UUID().uuidString,
        ownership: .upgrade(profile: APIServiceSessionState.profile(baseURL: baseURL, user: legacyUser))
      ),
      username: legacyUsername,
      password: legacyPassword,
      storage: .userDefaults,
      loginDraft: nil
    )
  }

  private func loggedOutInitialSession(
    baseURL: String,
    loginDraft: LoginDraft? = nil
  ) -> InitialSession {
    InitialSession(
      state: Self.loggedOutState(baseURL: baseURL),
      username: nil,
      password: nil,
      storage: .tombstone,
      loginDraft: loginDraft
    )
  }

  static func loggedOutState(baseURL: String) -> APIServiceSessionState {
    APIServiceSessionState(
      baseURL: baseURL,
      token: nil,
      currentUser: nil,
      imageNamespace: UUID().uuidString
    )
  }

  // MARK: 服务器地址

  func saveServerURL(_ baseURL: String) {
    defaults.set(baseURL, forKey: Self.serverURLKey)
  }

  nonisolated static func normalizedBaseURL(_ rawValue: String?) -> String? {
    guard let rawValue else { return nil }
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard let components = URLComponents(string: trimmed),
      ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
      components.host != nil
    else {
      return nil
    }
    return trimmed
  }

  // MARK: 会话标记与记录

  var hasMarker: Bool {
    defaults.object(forKey: Self.sessionMarkerKey) != nil
  }

  func loadMarker() -> StoredSessionMarker? {
    guard let data = defaults.data(forKey: Self.sessionMarkerKey) else { return nil }
    return try? JSONDecoder().decode(StoredSessionMarker.self, from: data)
  }

  private func saveMarker(_ marker: StoredSessionMarker) {
    guard let data = try? JSONEncoder().encode(marker) else { return }
    defaults.set(data, forKey: Self.sessionMarkerKey)
  }

  private func loadRecord(from storage: StoredSessionMarker.Storage) -> StoredSessionRecord? {
    let json: String?
    switch storage {
    case .keychain:
      json = keychain.read(
        service: Self.keychainService, account: Self.sessionRecordAccount)
    case .userDefaults:
      json = defaults.string(forKey: Self.sessionRecordAccount)
    case .tombstone:
      json = nil
    }
    guard let json, let data = json.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(StoredSessionRecord.self, from: data)
  }

  /// 无论新记录最终写到哪里，先让旧记录失效，包括删除失败的钥匙串项。
  func invalidateRecord(revision: UInt64) {
    saveMarker(StoredSessionMarker(revision: revision, storage: .tombstone))
    defaults.removeObject(forKey: Self.sessionRecordAccount)
    clearStoredSessionCredentials()
  }

  func saveRecordInKeychain(_ record: StoredSessionRecord) -> Bool {
    guard let data = try? JSONEncoder().encode(record),
      keychain.save(
        String(decoding: data, as: UTF8.self),
        service: Self.keychainService,
        account: Self.sessionRecordAccount)
    else { return false }
    saveMarker(StoredSessionMarker(revision: record.revision, storage: .keychain))
    return true
  }

  func savePlaintextRecord(_ record: StoredSessionRecord) -> Bool {
    guard let data = try? JSONEncoder().encode(record) else { return false }
    defaults.set(String(decoding: data, as: UTF8.self), forKey: Self.sessionRecordAccount)
    saveMarker(StoredSessionMarker(revision: record.revision, storage: .userDefaults))
    return true
  }

  func deleteKeychainRecord() {
    if !keychain.delete(
      service: Self.keychainService,
      account: Self.sessionRecordAccount
    ) {
      Logger.warning("Failed to delete keychain item for account: \(Self.sessionRecordAccount)")
    }
  }

  // MARK: 已保存用户

  /// 新格式记录里与当前 token 匹配的用户；记录不可信或没有时返回 `.missing`。
  func persistedCurrentUserState(storedToken: String) -> StoredCurrentUserState {
    if let marker = loadMarker(), marker.storage != .tombstone,
      let record = loadRecord(from: marker.storage),
      record.revision == marker.revision,
      record.token == storedToken,
      let storedUser = record.currentUser
    {
      guard storedUser.hasKnownFeaturePermissions else { return .missing }
      guard let restoredUser = storedUser.withRestoredAccessToken(storedToken) else {
        return .invalidToken
      }
      return .restored(restoredUser)
    }
    return .missing
  }

  /// 旧版独立 `currentUser` 项里的用户，只用于迁移前的兼容读取。
  func storedCurrentUserState(storedToken: String) -> StoredCurrentUserState {
    guard let storedUser = loadStoredCurrentUser() else { return .missing }
    guard storedUser.hasKnownFeaturePermissions else { return .missing }
    guard let restoredUser = storedUser.withRestoredAccessToken(storedToken) else {
      return .invalidToken
    }
    return .restored(restoredUser)
  }

  func loadStoredCurrentUser() -> Token? {
    guard
      let json = keychain.read(
        service: Self.keychainService, account: Self.currentUserAccount)
        ?? defaults.string(forKey: Self.currentUserAccount),
      let data = json.data(using: .utf8)
    else {
      return nil
    }
    return try? JSONDecoder().decode(Token.self, from: data)
  }

  var storedAccessToken: String? {
    keychain.read(
      service: Self.keychainService, account: Self.accessTokenAccount)
      ?? defaults.string(forKey: Self.accessTokenAccount)
  }

  private func clearStoredSessionCredentials() {
    for account in Self.legacyCredentialAccounts {
      if !keychain.delete(service: Self.keychainService, account: account) {
        Logger.warning("Failed to delete keychain item for account: \(account)")
      }
      defaults.removeObject(forKey: account)
    }
  }

  // MARK: 登录草稿

  private func loadLoginDraft() -> LoginDraft? {
    let json: String?
    let marker = loadLoginDraftMarker()
    if let marker {
      switch marker.storage {
      case .keychain:
        defaults.removeObject(forKey: Self.loginDraftAccount)
        return decodeLoginDraft(keychain.read(
          service: Self.keychainService, account: Self.loginDraftAccount))
      case .userDefaults:
        json = defaults.string(forKey: Self.loginDraftAccount)
      case .tombstone:
        defaults.removeObject(forKey: Self.loginDraftAccount)
        return nil
      }
    } else {
      // 只有完全没有标记时，才允许按旧版顺序迁移草稿。
      guard defaults.object(forKey: Self.loginDraftMarkerKey) == nil else {
        defaults.removeObject(forKey: Self.loginDraftAccount)
        return nil
      }
      json = defaults.string(forKey: Self.loginDraftAccount)
        ?? keychain.read(service: Self.keychainService, account: Self.loginDraftAccount)
    }

    guard let draft = decodeLoginDraft(json) else {
      // 清理损坏的无标记草稿时，防止下次启动重新读出更旧的钥匙串密码。
      if json != nil { clearLoginDraft() }
      return nil
    }
    // 旧版明文草稿只能迁入钥匙串，迁不进去时只保留预填信息。
    if draft.password != nil || marker == nil {
      return saveLoginDraft(draft)
    }
    return draft
  }

  @discardableResult
  func saveLoginDraft(_ draft: LoginDraft) -> LoginDraft {
    let revision = nextLoginDraftRevision()
    saveLoginDraftMarker(StoredSessionMarker(revision: revision, storage: .tombstone))
    defaults.removeObject(forKey: Self.loginDraftAccount)
    if draft.password != nil, let data = try? JSONEncoder().encode(draft),
      keychain.save(
        String(decoding: data, as: UTF8.self),
        service: Self.keychainService,
        account: Self.loginDraftAccount)
    {
      saveLoginDraftMarker(StoredSessionMarker(revision: revision, storage: .keychain))
      return draft
    }
    _ = keychain.delete(service: Self.keychainService, account: Self.loginDraftAccount)
    let prefill = draft.withoutPassword
    if let data = try? JSONEncoder().encode(prefill) {
      defaults.set(String(decoding: data, as: UTF8.self), forKey: Self.loginDraftAccount)
      saveLoginDraftMarker(StoredSessionMarker(revision: revision, storage: .userDefaults))
    }
    return prefill
  }

  func clearLoginDraft() {
    let revision = nextLoginDraftRevision()
    saveLoginDraftMarker(StoredSessionMarker(revision: revision, storage: .tombstone))
    _ = keychain.delete(
      service: Self.keychainService, account: Self.loginDraftAccount)
    defaults.removeObject(forKey: Self.loginDraftAccount)
  }

  private func decodeLoginDraft(_ json: String?) -> LoginDraft? {
    guard let json, let data = json.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(LoginDraft.self, from: data)
  }

  private func loadLoginDraftMarker() -> StoredSessionMarker? {
    guard let data = defaults.data(forKey: Self.loginDraftMarkerKey) else { return nil }
    return try? JSONDecoder().decode(StoredSessionMarker.self, from: data)
  }

  private func nextLoginDraftRevision() -> UInt64 {
    (loadLoginDraftMarker()?.revision ?? 0) &+ 1
  }

  private func saveLoginDraftMarker(_ marker: StoredSessionMarker) {
    guard let data = try? JSONEncoder().encode(marker) else { return }
    defaults.set(data, forKey: Self.loginDraftMarkerKey)
  }
}
