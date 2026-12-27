import Foundation

// MARK: - 落盘格式

/// 落盘的会话记录。`formatVersion` 缺失表示旧客户端只保存了分类，不区分“后端未配置功能开关”。
struct StoredSessionRecord: Codable, Equatable {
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

  var recordID: UUID?
  var loginID: UUID?

  enum CodingKeys: String, CodingKey {
    case formatVersion, revision, baseURL, token, currentUser, username, password
    case imageNamespace, ownership, lastConfirmedBackendVersion, recordID, loginID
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
  var recordID: UUID?
  var loginID: UUID?
  var legacyPersonalConsent = false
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

  nonisolated static let indexKey = "sessionAccounts.v1"
  static let migrationKey = "sessionAccounts.pending.v1"
  static let legacyConsentKey = "sessionPlaintextConsent.v1"
  nonisolated static let consentPrefix = "sessionPlaintextConsent.v2."
  private enum LegacyConsent: Codable { case account(String), server(String) }

  let defaults: UserDefaults
  private let keychain: any SessionKeychain
  private(set) var index: StoredAccountIndex
  private(set) var hasIndex: Bool

  init(defaults: UserDefaults = .standard, keychain: any SessionKeychain = KeychainHelper.shared) {
    self.defaults = defaults
    self.keychain = keychain
    hasIndex = defaults.object(forKey: Self.indexKey) != nil
    index = Self.readIndex(defaults) ?? StoredAccountIndex()
  }

  private static func readIndex(_ defaults: UserDefaults) -> StoredAccountIndex? {
    guard let data = defaults.data(forKey: indexKey),
      let index = try? JSONDecoder().decode(StoredAccountIndex.self, from: data),
      Set(index.accounts.map(\.id)).count == index.accounts.count,
      Set(index.accounts.map(\.profileKey)).count == index.accounts.count
    else { return nil }
    return index
  }

  @discardableResult
  func saveIndex(_ next: StoredAccountIndex) -> Bool {
    if hasIndex, next == index { return true }
    guard let data = try? JSONEncoder().encode(next) else { return false }
    defaults.set(data, forKey: Self.indexKey)
    guard Self.readIndex(defaults) == next else { return false }
    hasIndex = true
    index = next
    return true
  }

  // 每个账号的授权独立保存。撤回先删除授权，索引更新中断也不能重新允许明文。
  func consent(for profile: String) -> StoredPlaintextConsent {
    guard let data = defaults.data(forKey: Self.consentPrefix + profile),
      let value = try? JSONDecoder().decode(StoredPlaintextConsent.self, from: data)
    else { return StoredPlaintextConsent() }
    return value
  }

  func saveConsent(_ consent: StoredPlaintextConsent, for profile: String) -> Bool {
    let key = Self.consentPrefix + profile
    if consent == StoredPlaintextConsent() {
      defaults.removeObject(forKey: key)
      return defaults.object(forKey: key) == nil
    }
    guard let data = try? JSONEncoder().encode(consent) else { return false }
    defaults.set(data, forKey: key)
    return defaults.data(forKey: key) == data
  }

  func revokeConsent(for profile: String) -> Bool {
    // 接管中断时旧记录仍是恢复来源。只撤销其授权，不动仍保存在钥匙串的凭据。
    if !hasIndex {
      defaults.removeObject(forKey: Self.legacyConsentKey)
      guard defaults.object(forKey: Self.legacyConsentKey) == nil else { return false }
    }
    return saveConsent(StoredPlaintextConsent(), for: profile)
  }

  func endTemporaryConsent(for profile: String) {
    var value = consent(for: profile)
    guard value.temporary != nil else { return }
    value.temporary = nil
    if !saveConsent(value, for: profile) {
      Logger.warning("[Session] 未能清理已失效的临时明文授权")
    }
  }

  /// 迁移可跨进程重试。新登录不使用这个目标，避免误接管上次中断的凭据。
  func migrationTarget(for profile: String) -> UUID {
    if let pending = defaults.stringArray(forKey: Self.migrationKey), pending.count == 2,
      pending[0] == profile, let id = UUID(uuidString: pending[1]) { return id }
    let id = UUID()
    defaults.set([profile, id.uuidString], forKey: Self.migrationKey)
    return id
  }

  @discardableResult
  func retireLegacySession() -> Bool {
    if let pending = defaults.stringArray(forKey: Self.migrationKey),
      let raw = pending.last, let id = UUID(uuidString: raw), index.account(id) == nil {
      discardRecord(id)
    }
    let retired = discardRecord(nil)
    defaults.removeObject(forKey: Self.legacyConsentKey)
    defaults.removeObject(forKey: Self.migrationKey)
    return retired
  }

  // MARK: 启动恢复

  func loadInitialSession(waitForSelection: Bool = false) -> InitialSession {
    if waitForSelection { return loggedOutInitialSession(baseURL: Self.defaultBaseURL) }
    let storedBaseURL = Self.normalizedBaseURL(defaults.string(forKey: Self.serverURLKey))
    let fallbackBaseURL = storedBaseURL ?? Self.defaultBaseURL
    let persistedLoginDraft = loadLoginDraft()
    if hasIndex {
      // 已接管后即使索引为空或损坏，也绝不再尝试旧字段。
      if defaults.object(forKey: Self.migrationKey) != nil || defaults.object(forKey: Self.legacyConsentKey) != nil {
        retireLegacySession()
      }
      if let id = index.restoreID, let restored = restoreAccount(id) { return restored }
      return loggedOutInitialSession(baseURL: fallbackBaseURL, loginDraft: persistedLoginDraft)
    }
    if hasMarker { clearLegacyDefaults() }
    if let marker = marker(for: nil) {
      let restored = restoreInitialSession(
        from: marker,
        fallbackBaseURL: fallbackBaseURL,
        loginDraft: persistedLoginDraft
      )
      if restored.storage != .userDefaults {
        defaults.removeObject(forKey: Self.sessionRecordAccount)
      }
      return applyLegacyConsent(to: restored)
    }

    defaults.removeObject(forKey: Self.sessionRecordAccount)
    // 新格式标记存在但无法解码时必须失败关闭，不能退回旧字段复活已退出的账号。
    if hasMarker {
      return loggedOutInitialSession(baseURL: fallbackBaseURL, loginDraft: persistedLoginDraft)
    }

    return applyLegacyConsent(to: migrateLegacyInitialSession(
      baseURL: storedBaseURL,
      fallbackBaseURL: fallbackBaseURL,
      persistedLoginDraft: persistedLoginDraft
    ))
  }

  private func applyLegacyConsent(to session: InitialSession) -> InitialSession {
    var session = session
    if let profile = session.state.profileKey, let data = defaults.data(forKey: Self.legacyConsentKey),
      let scopes = try? JSONDecoder().decode([LegacyConsent].self, from: data) {
      session.legacyPersonalConsent = scopes.contains {
        if case .account(let key) = $0 { return key == profile }
        return false
      }
    } else if session.state.token == nil {
      defaults.removeObject(forKey: Self.legacyConsentKey)
    }
    return session
  }

  /// 后台只读。不可用的记录由本人登录或移除时处理，不能在别人的会话中清除。
  func readAccount(_ account: StoredAccount) -> InitialSession? {
    guard account.reason == nil, index.account(account.id) == account,
      let marker = marker(for: account.id), marker.storage != .tombstone,
      marker.storage != .userDefaults || consent(for: account.profileKey).permits(account.loginID)
    else { return nil }
    let result = restoreInitialSession(
      from: marker, fallbackBaseURL: account.baseURL, loginDraft: nil, account: account, switching: true)
    guard result.state.token?.nilIfBlank != nil, result.state.ownership.lastConfirmed == account.lastOwner else {
      return nil
    }
    return result
  }

  func restoreAccount(_ id: UUID, switching: Bool = false) -> InitialSession? {
    guard let account = index.account(id), account.reason == nil else { return nil }
    let stored = marker(for: id)
    if stored?.storage != .userDefaults { defaults.removeObject(forKey: Self.recordKey(id)) }
    guard let marker = stored, marker.storage != .tombstone else { return nil }
    if marker.storage == .userDefaults, !consent(for: account.profileKey).permits(account.loginID) {
      invalidateRecord(revision: marker.revision &+ 1, id: id)
      return nil
    }
    let result = restoreInitialSession(
      from: marker, fallbackBaseURL: account.baseURL, loginDraft: nil, account: account, switching: switching)
    guard result.state.token != nil else {
      defaults.removeObject(forKey: Self.recordKey(id))
      return nil
    }
    return result
  }

  private func restoreInitialSession(
    from marker: StoredSessionMarker,
    fallbackBaseURL: String,
    loginDraft: LoginDraft?, account: StoredAccount? = nil, switching: Bool = false
  ) -> InitialSession {
    guard marker.storage != .tombstone,
      let record = loadRecord(from: marker.storage, id: account?.id),
      record.recordID == account?.id, record.loginID == account?.loginID,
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
    if let account, profile != account.profileKey || normalizedURL != account.baseURL {
      return loggedOutInitialSession(baseURL: fallbackBaseURL)
    }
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
        imageNamespace: switching ? UUID().uuidString : record.imageNamespace,
        ownership: ownership,
        backendVersion: profile == nil ? .unknown : BackendVersion(record.lastConfirmedBackendVersion).pending
      ),
      username: record.username,
      password: record.password,
      storage: marker.storage,
      loginDraft: nil,
      formatVersion: record.formatVersion, recordID: record.recordID, loginID: record.loginID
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
    let secureToken = keychain.read(service: Self.keychainService, account: Self.accessTokenAccount)
    guard let legacyToken = secureToken ?? defaults.string(forKey: Self.accessTokenAccount), !legacyToken.isEmpty else {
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
    // 旧版各字段可分散在两处。保留钥匙串里的来源，明文副本读入内存后即清除。
    if secureToken != nil { clearLegacyDefaults() }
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
      storage: secureToken == nil ? .userDefaults : .keychain,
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
      components.host?.isEmpty == false,
      components.percentEncodedQuery == nil, components.percentEncodedFragment == nil
    else {
      return nil
    }
    return trimmed
  }

  // MARK: 会话标记与记录

  var hasMarker: Bool {
    defaults.object(forKey: Self.sessionMarkerKey) != nil
  }

  static func recordKey(_ id: UUID?) -> String {
    id.map { "sessionRecord.v3.\($0.uuidString)" } ?? sessionRecordAccount
  }

  static func markerKey(_ id: UUID?) -> String {
    id.map { "sessionMarker.v3.\($0.uuidString)" } ?? sessionMarkerKey
  }

  func marker(for id: UUID?) -> StoredSessionMarker? {
    guard let data = defaults.data(forKey: Self.markerKey(id)) else { return nil }
    return try? JSONDecoder().decode(StoredSessionMarker.self, from: data)
  }

  func savedStorage(for id: UUID) -> StoredSessionMarker.Storage? {
    guard let account = index.account(id), account.reason == nil,
      let storage = marker(for: id)?.storage, storage != .tombstone else { return nil }
    return storage
  }

  func nextRevision(for id: UUID?) -> UInt64 {
    (marker(for: id)?.revision ?? 0) &+ 1
  }

  private func saveMarker(_ marker: StoredSessionMarker, id: UUID?) {
    guard let data = try? JSONEncoder().encode(marker) else { return }
    defaults.set(data, forKey: Self.markerKey(id))
  }

  private func loadRecord(from storage: StoredSessionMarker.Storage, id: UUID?) -> StoredSessionRecord? {
    let key = Self.recordKey(id)
    let json: String?
    switch storage {
    case .keychain: json = keychain.read(service: Self.keychainService, account: key)
    case .userDefaults: json = defaults.string(forKey: key)
    case .tombstone: json = nil
    }
    guard let json else { return nil }
    return try? JSONDecoder().decode(StoredSessionRecord.self, from: Data(json.utf8))
  }

  private func markInvalid(revision: UInt64, id: UUID?) {
    saveMarker(StoredSessionMarker(revision: revision, storage: .tombstone), id: id)
    defaults.removeObject(forKey: Self.recordKey(id))
  }

  func invalidateRecord(revision: UInt64, id: UUID?) {
    markInvalid(revision: revision, id: id)
    if id == nil { clearStoredSessionCredentials() }
  }

  /// 按恢复入口仍能读到的标记核对。删除另一种存储里的副本不能证明本次登录已失效。
  @discardableResult
  func discardRecord(_ id: UUID?, keepingMarker: Bool = false) -> Bool {
    markInvalid(revision: nextRevision(for: id), id: id)
    let legacyTokenRemoved = id != nil || clearStoredSessionCredentials()
    let keychainRemoved = deleteKeychainRecord(id: id)
    if let id, !keepingMarker, keychainRemoved {
      defaults.removeObject(forKey: Self.markerKey(id))
    }
    switch marker(for: id)?.storage {
    case .tombstone: return true
    case .keychain: return keychainRemoved
    case .userDefaults: return defaults.object(forKey: Self.recordKey(id)) == nil
    case nil:
      // 只有未接管、且从未写入过标记的旧格式才可能恢复独立的 accessToken。
      return id != nil || hasMarker || legacyTokenRemoved
    }
  }

  /// 先撤销旧 revision，再发布新位置。拒绝保存后即使钥匙串恢复也要遵守本次选择。
  func writeCredentials(
    _ record: StoredSessionRecord, allowPlaintext: Bool, declined: Bool
  ) -> StoredSessionMarker.Storage {
    invalidateRecord(revision: record.revision, id: record.recordID)
    if !declined, saveRecordInKeychain(record) { return .keychain }
    deleteKeychainRecord(id: record.recordID)
    if !declined, allowPlaintext, savePlaintextRecord(record) { return .userDefaults }
    return .tombstone
  }

  func saveRecordInKeychain(_ record: StoredSessionRecord) -> Bool {
    guard let data = try? JSONEncoder().encode(record),
      keychain.save(String(decoding: data, as: UTF8.self),
        service: Self.keychainService, account: Self.recordKey(record.recordID))
    else { return false }
    saveMarker(StoredSessionMarker(revision: record.revision, storage: .keychain), id: record.recordID)
    return true
  }

  private func savePlaintextRecord(_ record: StoredSessionRecord) -> Bool {
    guard let data = try? JSONEncoder().encode(record) else { return false }
    defaults.set(String(decoding: data, as: UTF8.self), forKey: Self.recordKey(record.recordID))
    saveMarker(StoredSessionMarker(revision: record.revision, storage: .userDefaults), id: record.recordID)
    return true
  }

  enum AccountCommit {
    case saved
    case unreadable
    case indexFailed
  }

  /// 仅用于用户主动登录。新行先按未保存登记，凭据写完才允许冷启动恢复。
  func registerLogin(_ record: StoredSessionRecord) -> Bool {
    var next = index
    guard var row = StoredAccount(record, previous: index.account(record.recordID), defaults: defaults) else {
      return false
    }
    row.reason = .notSaved
    next.upsert(row)
    let first = !hasIndex
    guard saveIndex(next) else { return false }
    if first { retireLegacySession() }
    return true
  }

  /// 只在原记录仍可恢复、目标完整时完成接管。主动拒绝保存时直接发布失效状态。
  func commitAccount(
    _ record: StoredSessionRecord, storage: StoredSessionMarker.Storage,
    upgrading: Bool, retainsAccounts: Bool
  ) -> AccountCommit {
    let previous = index.account(record.recordID)
    guard var account = StoredAccount(record, previous: previous, defaults: defaults) else { return .indexFailed }
    if upgrading, storage != .tombstone, !verifies(record, storage: storage) {
      discardRecord(account.id)
      Logger.error("[Session] 无法校验迁移后的登录记录")
      return .unreadable
    }
    var next = index
    if !retainsAccounts {
      for old in next.accounts where old.id != account.id {
        discardRecord(old.id)
        endTemporaryConsent(for: old.profileKey)
      }
      next.accounts.removeAll()
    }
    if storage == .tombstone { account.reason = .notSaved }
    next.upsert(account)
    let first = !hasIndex
    guard saveIndex(next) else {
      if !upgrading, storage != .tombstone, index.restoreID == account.id,
        previous?.matchesLoginAndCleanup(account) == true, Self.readIndex(defaults) == index,
        verifies(record, storage: storage) {
        Logger.warning("[Session] 登录记录已保存，账号展示资料未更新")
        return .saved
      }
      discardRecord(account.id)
      Logger.error("[Session] 无法保存账号索引")
      return .indexFailed
    }
    if first { retireLegacySession() }
    return .saved
  }

  /// 旧记录迁移必须确认目标可读，才可发布索引、淘汰来源。
  private func verifies(_ record: StoredSessionRecord, storage: StoredSessionMarker.Storage) -> Bool {
    guard let marker = marker(for: record.recordID), marker.storage == storage,
      marker.revision == record.revision,
      let copy = loadRecord(from: storage, id: record.recordID)
    else { return false }
    return copy == record
  }

  @discardableResult
  func deleteKeychainRecord(id: UUID?) -> Bool {
    let success = keychain.delete(service: Self.keychainService, account: Self.recordKey(id))
    if !success { Logger.warning("[Session] 删除钥匙串登录记录失败") }
    return success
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
    guard !hasIndex else { return nil }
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

  private func clearLegacyDefaults() {
    for account in Self.legacyCredentialAccounts { defaults.removeObject(forKey: account) }
  }

  @discardableResult
  private func clearStoredSessionCredentials() -> Bool {
    clearLegacyDefaults()
    var tokenRemoved = defaults.object(forKey: Self.accessTokenAccount) == nil
    for account in Self.legacyCredentialAccounts {
      if !keychain.delete(service: Self.keychainService, account: account) {
        if account == Self.accessTokenAccount { tokenRemoved = false }
        Logger.warning("Failed to delete keychain item for account: \(account)")
      }
    }
    return tokenRemoved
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
