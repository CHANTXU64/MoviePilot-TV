import Foundation

/// 失效标记和凭据独立于列表。列表能回答“移除谁”，不能证明该账号仍能登录。
struct StoredAccount: Codable, Equatable, Identifiable {
  nonisolated enum SignInReason: String, Codable { case signedOut, expired, mfaUnsupported, notSaved }

  let id: UUID
  let profileKey: String
  let baseURL: String
  let username: String
  let displayName: String
  let isAdministrator: Bool
  let backendVersion: String?
  let loginID: UUID
  var reason: SignInReason?

  /// 退出后只用于评估移除范围和清理，不能反向填入新会话的 ownership。
  let lastOwner: AccountOwner?
  var trialMigration: AccountOwnership.TrialMigration?
  /// 同一用户可能在已核实分区和服务端不支持归属时的分区之间往返。
  struct CleanupPartition: Codable, Equatable {
    let owner: AccountOwner
    let migration: AccountOwnership.TrialMigration?
  }
  private var alternatePartition: CleanupPartition?
  /// 重登时暂未读到归属，沿用的 lastOwner 不能证明新登录使用过这个分区。
  private var awaitingOwnerConfirmation: Bool?
  var cleanupPartitions: [CleanupPartition] {
    guard let lastOwner else { return [] }
    let current = CleanupPartition(owner: lastOwner, migration: trialMigration)
    guard let alternatePartition, awaitingOwnerConfirmation != true else { return [current] }
    return lastOwner == .unsupported ? [alternatePartition, current] : [current, alternatePartition]
  }
  /// 已启用的主屏命名空间。重登产生的候选值不能提前替换仍在展示的那份。
  var imageNamespace: String

  var cleanupIdentity: AccountIdentity? {
    lastOwner.map { AccountIdentity(profileKey: profileKey, owner: $0) }
  }

  /// 刷新展示资料失败时，原行必须仍能定位同一份登录及清理范围。
  func matchesLoginAndCleanup(_ other: StoredAccount) -> Bool {
    id == other.id && loginID == other.loginID && profileKey == other.profileKey
      && baseURL == other.baseURL && reason == other.reason && lastOwner == other.lastOwner
      && imageNamespace == other.imageNamespace && trialMigration == other.trialMigration
      && alternatePartition == other.alternatePartition && awaitingOwnerConfirmation == other.awaitingOwnerConfirmation
  }

  @MainActor
  init?(_ record: StoredSessionRecord, previous: StoredAccount?, defaults: UserDefaults) {
    guard let id = record.recordID, let loginID = record.loginID, let user = record.currentUser,
      let profile = APIServiceSessionState.profile(baseURL: record.baseURL, user: user)
    else { return nil }
    self.id = id
    self.loginID = loginID
    profileKey = profile
    baseURL = record.baseURL
    username = record.username.flatMap { $0.isEmpty ? nil : $0 } ?? user.user_name
    displayName = user.user_name
    isAdministrator = user.canRequestSuperUserEndpoints
    lastOwner = record.ownership?.lastConfirmed ?? previous?.lastOwner
    let sameOwner = previous?.lastOwner == lastOwner
    if let previous, let before = previous.lastOwner, let lastOwner {
      let sameLogin = previous.loginID == loginID && previous.awaitingOwnerConfirmation != true
      if record.ownership?.lastConfirmed == nil {
        if !sameLogin { awaitingOwnerConfirmation = true }
        alternatePartition = previous.alternatePartition
      } else if sameLogin || previous.hasVerifiedOwner(lastOwner) {
        // 跨登录只在重新核实为同一用户时保留另一侧。只拿到 403 不能证明身份。
        if sameOwner {
          alternatePartition = previous.alternatePartition
        } else if before == .unsupported || lastOwner == .unsupported {
          alternatePartition = CleanupPartition(owner: before, migration: previous.trialMigration)
        }
      }
    }
    backendVersion = record.lastConfirmedBackendVersion ?? (sameOwner ? previous?.backendVersion : nil)
    imageNamespace = (sameOwner ? previous?.imageNamespace : nil) ?? record.imageNamespace
    trialMigration = record.ownership?.trialMigration
    // 首次写迁移日志就中断时，旧绑定仍是移除来源的唯一依据。不能赋回新会话。
    let priorBinding = sameOwner ? previous?.trialMigration : previous?.alternatePartition?.migration
    if trialMigration == nil, let binding = priorBinding,
      binding.destination == cleanupIdentity?.trialKey,
      EpisodeTrialStorage.hasData(in: binding.source, defaults: defaults) {
      trialMigration = binding
    }
  }

  private func hasVerifiedOwner(_ owner: AccountOwner) -> Bool {
    guard case .verified = owner else { return false }
    return lastOwner == owner || alternatePartition?.owner == owner
  }
}

struct StoredAccountIndex: Codable, Equatable {
  var accounts: [StoredAccount] = []
  var lastUsedID: UUID?
  var restoreID: UUID?

  func account(_ id: UUID?) -> StoredAccount? {
    accounts.first { $0.id == id }
  }

  func account(profile: String) -> StoredAccount? {
    accounts.first { $0.profileKey == profile }
  }

  mutating func upsert(_ account: StoredAccount) {
    if let i = accounts.firstIndex(where: { $0.id == account.id }) {
      accounts[i] = account
    } else {
      accounts.append(account)
    }
    lastUsedID = account.id
    restoreID = account.reason == nil ? account.id : nil
  }
}

/// 本次登录的临时许可不能覆盖此前已核实的个人决定。两者都只适用于同一个 profileKey。
struct StoredPlaintextConsent: Codable, Equatable {
  struct Confirmed: Codable, Equatable {
    let owner: AccountOwner
    let loginID: UUID
  }

  /// 旧版只记过地址和编号，缺少原 owner 时不能替首次探测到的用户授予长期许可。
  enum Temporary: Codable, Equatable {
    case pending(UUID)
    case legacy(UUID, owner: AccountOwner?)

    var loginID: UUID {
      switch self {
      case .pending(let id), .legacy(let id, _): id
      }
    }
  }

  var confirmed: Confirmed?
  var temporary: Temporary?

  func permits(_ loginID: UUID) -> Bool {
    confirmed?.loginID == loginID || temporary?.loginID == loginID
  }
}
